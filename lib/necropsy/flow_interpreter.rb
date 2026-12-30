# frozen_string_literal: true

require 'prism'

module Necropsy
  class FlowInterpreter
    DEFAULT_MAX_STEPS = 512
    MAX_ATOMS = 8
    REFLECTIVE_CALLS = %i[method public_method instance_method public_instance_method].freeze
    SEND_CALLS = %i[send public_send __send__].freeze
    LAMBDA_CALLS = %i[call [] === yield].freeze
    ARRAY_ITERATORS = %i[each map collect filter filter_map reject select flat_map reverse_each].freeze
    MUTATING_CALLS = %i[
      []= << append bytesplice clear compare_by_identity concat default= default_proc= delete delete_at
      define_singleton_method delete_if extend fill force_encoding insert instance_eval instance_exec keep_if
      pop prepend push rehash replace setbyte shift singleton_class store unshift update
    ].freeze
    MUTATING_INDEX_NODES = %i[index_and_write_node index_operator_write_node index_or_write_node index_target_node].freeze
    LOCAL_WRITE = /\Alocal_variable_(?:.+_)?(?:write|target)_node\z/
    class StepBudgetExceeded < StandardError; end
    ControlTransfer = Data.define(:kind, :fact)

    def initialize(constant_resolver:, max_steps: DEFAULT_MAX_STEPS, constant_facts: {}, allow_constant_writes: true,
                   constant_lookup: nil, const_get_lookup: nil, on_uncertain_join: nil, native_array_iterators: ARRAY_ITERATORS)
      @constant_resolver = constant_resolver
      @constant_lookup = constant_lookup
      @const_get_lookup = const_get_lookup
      @on_uncertain_join = on_uncertain_join
      @native_array_iterators = native_array_iterators
      @max_steps = Integer(max_steps)
      @initial_constant_facts = constant_facts.transform_keys(&:to_s)
      @allow_constant_writes = allow_constant_writes
    end

    def analyze(body, parameters: nil)
      @locals = {}
      @unbound_locals = nil
      @parameters = parameters
      @rest_names = if parameters&.rest || parameters&.keyword_rest
                      [parameters.rest, parameters.keyword_rest].filter_map { |rest| rest.name if rest.respond_to?(:name) }
                    end
      @rest_names&.each { |name| @locals[name] = unbound_local(name) }
      @rest_writes = @rest_reads = nil
      @rest_steps = 0
      @invalidated_facts = {}.compare_by_identity
      @frozen_facts = {}.compare_by_identity
      @fact_dependents = {}.compare_by_identity
      @joined_facts = {}.compare_by_identity
      @container_entries = {}.compare_by_identity
      @receiver_facts = {}.compare_by_identity
      @value_facts = {}.compare_by_identity
      @super_locals = nil
      @issues = []
      @return_facts = []
      @constant_facts = @initial_constant_facts.dup
      @external_mutable_facts = {}.compare_by_identity
      @steps = 0
      value = evaluate(body)
      FlowResult.new(
        receiver_facts: @receiver_facts,
        value_facts: @value_facts,
        super_locals: @super_locals,
        rest_writes: @rest_writes,
        return_fact: return_fact(value),
        issues: @issues,
        steps: @steps,
        constant_facts: @constant_facts
      )
    rescue StepBudgetExceeded
      FlowResult.new(
        receiver_facts: @receiver_facts,
        value_facts: @value_facts,
        super_locals: @super_locals,
        rest_writes: @rest_writes,
        return_fact: ValueFact.unknown(:step_budget),
        issues: [*@issues, 'step_budget'],
        steps: @steps,
        constant_facts: @constant_facts
      )
    end

    private

    def evaluate(node)
      return ValueFact.unknown(:missing_value) unless node

      consume_step!
      value = case node
              when Prism::ProgramNode, Prism::EmbeddedStatementsNode
                evaluate(node.statements)
              when Prism::StatementsNode
                evaluate_statements(node)
              when Prism::ClassNode, Prism::ModuleNode, Prism::DefNode, Prism::SingletonClassNode
                evaluate_declaration(node)
              when Prism::ParenthesesNode
                evaluate(node.body)
              when Prism::BeginNode
                node.rescue_clause || node.ensure_clause ? evaluate_unsupported(node) : evaluate(node.statements)
              when Prism::IfNode
                evaluate_conditional(node, node.subsequent)
              when Prism::UnlessNode
                evaluate_conditional(node, node.else_clause)
              when Prism::CaseNode
                evaluate_case(node)
              when Prism::ElseNode
                evaluate_clause(node)
              when Prism::WhenNode
                evaluate_when(node)
              when Prism::AndNode, Prism::OrNode
                evaluate_logical(node)
              when Prism::LocalVariableAndWriteNode, Prism::LocalVariableOrWriteNode
                current = @locals.fetch(node.name) { nil_fact }
                evaluate_unsupported(node)
                @locals[node.name] = uncertain_join(node.type, [current, @value_facts[node.value]].compact)
              when Prism::LocalVariableWriteNode
                assign_local(node)
              when Prism::LocalVariableReadNode
                @locals.fetch(node.name) { unbound_local(node.name) }
              when Prism::CallNode
                evaluate_call(node)
              when Prism::ForwardingSuperNode
                record_super_locals(node)
                evaluate_unsupported(node)
              when Prism::ReturnNode
                evaluate_return(node)
              when Prism::BreakNode
                evaluate_transfer(node, :break)
              when Prism::NextNode
                evaluate_transfer(node, :next)
              when Prism::ArrayNode
                evaluate_array(node)
              when Prism::HashNode
                evaluate_hash(node)
              when Prism::LambdaNode, Prism::BlockNode
                evaluate_callable(node)
              when Prism::NilNode
                ValueFact.new(kind: :nil, exact: true, nilable: true, origin: :literal)
              when Prism::TrueNode, Prism::FalseNode
                ValueFact.new(kind: :boolean, values: [node.type.to_s.delete_suffix('_node')], origin: :literal)
              when Prism::IntegerNode
                ValueFact.new(kind: :integer_set, values: [node.value.to_s], origin: :literal)
              when Prism::SymbolNode, Prism::StringNode
                literal_name_fact(node)
              when Prism::InterpolatedStringNode, Prism::InterpolatedSymbolNode
                evaluate_interpolated(node)
              when Prism::ConstantReadNode, Prism::ConstantPathNode
                constant_value(node)
              when Prism::ConstantWriteNode
                assign_constant(node)
              else
                evaluate_unsupported(node)
              end
      value = current_fact(value)
      @value_facts[node] = transfer?(value) ? value.fact : value
      value
    end

    def evaluate_statements(node)
      value = ValueFact.unknown(:empty_statements)
      node.body.each do |child|
        value = evaluate(child)
        break if transfer?(value)
      end
      value
    end

    def evaluate_declaration(node)
      enclosing_scope_children(node).each do |expression|
        value = evaluate(expression)
        return value if transfer?(value)
      end
      invalidate_namespace_constants(node) unless node.is_a?(Prism::DefNode)
      ValueFact.unknown(node.type)
    end

    def enclosing_scope_children(node)
      case node
      when Prism::ClassNode, Prism::ModuleNode
        parent = node.constant_path.parent if node.constant_path.is_a?(Prism::ConstantPathNode)
        superclass = node.superclass if node.is_a?(Prism::ClassNode)
        [parent, superclass].compact
      when Prism::DefNode
        [node.receiver].compact
      when Prism::SingletonClassNode
        [node.expression]
      else
        node.compact_child_nodes
      end
    end

    def invalidate_namespace_constants(node)
      body = node.body
      return unless body
      return if body.is_a?(Prism::StatementsNode) && body.body.all? { |statement| statement.is_a?(Prism::DefNode) && !statement.receiver }

      # An executing namespace body can mutate objects shared through constants.
      facts = @constant_facts.values.select { |fact| fact&.exact && mutable_kind?(fact.kind) }
      facts.concat(@external_mutable_facts.keys) if @external_mutable_facts
      invalidate_yielded_facts(facts) unless facts.empty?
      @external_mutable_facts = nil
    end

    def evaluate_clause(node)
      evaluate(node.statements)
    end

    def evaluate_conditional(node, alternative)
      predicate = evaluate(node.predicate)
      return predicate if transfer?(predicate)

      branches = [evaluate_branch(node.statements)]
      branches << (alternative ? evaluate_branch(alternative) : implicit_branch)
      join_branch_results(branches)
    end

    def evaluate_case(node)
      predicate = evaluate(node.predicate) if node.predicate
      return predicate if transfer?(predicate)

      branches = node.conditions.map { |condition| evaluate_branch(condition) }
      branches << if node.else_clause
                    evaluate_branch(node.else_clause)
                  else
                    implicit_branch
                  end
      join_branch_results(branches)
    end

    def evaluate_when(node)
      node.conditions.each do |condition|
        value = evaluate(condition)
        return value if transfer?(value)
      end
      evaluate(node.statements)
    end

    def evaluate_branch(branch, locals = @locals)
      previous = @locals
      @locals = locals.dup
      value = evaluate(branch)
      [value, @locals, transfer?(value) ? value.kind : nil]
    ensure
      @locals = previous
    end

    def implicit_branch
      [nil_fact, @locals.dup, nil]
    end

    def join_branch_results(branches)
      normal_branches = branches.reject { |branch| branch[2] }
      return join_transfers(branches) if normal_branches.empty?

      values = normal_branches.map(&:first)
      branch_locals = normal_branches.map { |branch| branch[1] }
      names = branch_locals.flat_map(&:keys).uniq
      @locals = names.to_h do |name|
        join = join_facts(branch_locals.map { |locals| locals.fetch(name, ValueFact.unknown(:branch_unbound)) })
        [name, join]
      end
      join_facts(values)
    end

    def evaluate_logical(node)
      left = evaluate(node.left)
      return left if transfer?(left)

      right_branch = evaluate_branch(node.right)
      value = join_branch_results([[left, @locals.dup, nil], right_branch])
      if node.is_a?(Prism::OrNode) && left.origin == 'rest_element' && !right_branch.last && right_branch.first.exact_instance_types?
        return left.with(summary: left.summary.merge('default' => right_branch.first.to_h, 'or_default' => true))
      end

      value
    end

    def unbound_local(name)
      @unbound_locals ||= {}
      @unbound_locals[name] ||= ValueFact.new(kind: :unknown, exact: false, origin: :unbound_local, summary: { 'local' => name.to_s })
    end

    def assign_local(node)
      value = evaluate(node.value)
      return value if transfer?(value)

      @locals[node.name] = value
      value
    end

    def evaluate_call(node)
      lambda = invoked_lambda(node)
      receiver_fact = evaluate(node.receiver) if node.receiver && !lambda
      return receiver_fact if transfer?(receiver_fact)
      return receiver_fact if node.safe_navigation? && receiver_fact&.kind == :nil && receiver_fact.exact

      arguments = Array(node.arguments&.arguments)
      arguments.each do |argument|
        argument_fact = evaluate(argument)
        return argument_fact if transfer?(argument_fact)
      end
      if node.block.is_a?(Prism::BlockArgumentNode) && node.block.expression
        block_fact = evaluate(node.block.expression)
        return block_fact if transfer?(block_fact)
      end
      if lambda
        invalidate_block_effects(lambda, nil, arguments)
        receiver_fact = evaluate(node.receiver)
      end
      receiver_fact = current_fact(receiver_fact)
      @receiver_facts[node.receiver] = receiver_fact if node.receiver
      if node.block.is_a?(Prism::BlockNode)
        iterator = node.name if node.receiver.is_a?(Prism::ArrayNode) && arguments.empty? && ARRAY_ITERATORS.include?(node.name)
        invalidate_block_effects(node.block, receiver_fact, arguments, array_iterator: iterator)
      end
      return callable_result(receiver_fact) if lambda

      mutates = mutating_call?(node, arguments.first, current_fact(@value_facts[arguments.first]))
      return receiver_fact if receiver_fact&.origin == 'rest_element' && node.name == :itself && arguments.empty?

      if @rest_names && rest_parameter?(receiver_fact)
        receiver_fact = rest_after_arguments(node, receiver_fact)
        if mutates
          updated = record_rest_write(receiver_fact, node.name, arguments, node.block)
          return updated if %i[<< append clear concat insert merge! prepend push replace reverse! rotate! unshift update].include?(node.name)
        end
        return receiver_fact if node.name == :itself && arguments.empty?
        return copy_rest(receiver_fact) if %i[dup clone].include?(node.name) && arguments.empty?

        element = rest_element(node, receiver_fact, arguments)
        return element if element
      end
      invalidate_mutable_fact(receiver_fact) if mutates
      return ControlTransfer.new(kind: :raise, fact: ValueFact.unknown(:raised)) if node.name == :raise && !node.receiver

      if node.name == :freeze && arguments.empty? && !node.block && receiver_fact&.exact &&
         %i[array_node hash_node string_node symbol_node].include?(node.receiver.type)
        @frozen_facts[receiver_fact] = true
        return receiver_fact
      end

      receiver_fact = current_fact(receiver_fact)
      return transparent_wrapper(node) if transparent_wrapper?(node)
      return container_lookup(receiver_fact, arguments) if receiver_fact && %i[[] fetch dig values_at].include?(node.name)
      return callable_result(receiver_fact) if node.name == :call && receiver_fact

      if node.name == :singleton_class && arguments.empty?
        return receiver_fact.with(kind: :singleton_class) if receiver_fact&.kind == :class_object

        return ValueFact.new(kind: :singleton_class, exact: false, origin: :singleton_class)
      end
      return receiver_fact.with(summary: receiver_fact.summary.merge('bound' => true)) if node.name == :bind && receiver_fact&.from_unbound_method?
      return reflective_callable(node, receiver_fact) if REFLECTIVE_CALLS.include?(node.name)
      return reflected_constant(receiver_fact, arguments) if node.name == :const_get && @const_get_lookup && receiver_fact&.exact_class_object?
      return ValueFact.instance_types(receiver_fact.values) if node.name == :new && receiver_fact&.exact_class_object?
      return concatenate_strings(receiver_fact, arguments.first) if node.name == :+ && receiver_fact

      ValueFact.unknown(:call_result)
    end

    RestWrite = Data.define(:receiver, :name, :arguments, :key)
    private_constant :RestWrite

    def rest_parameter?(fact)
      return false unless fact&.origin == 'unbound_local'

      name = fact.summary.fetch('local').to_sym
      @rest_names.include?(name) && !@block_scopes&.any? { |block, _| block.locals.include?(name) }
    end

    def rest_element(node, receiver, arguments)
      key = case node.name
            when :first, :shift then 0 if arguments.empty?
            when :last, :pop then -1 if arguments.empty?
            when :[], :fetch, :delete, :delete_at
              rest_key(arguments.first) if arguments.one? || (node.name == :fetch && arguments.size == 2)
            end
      return unless key

      default = @value_facts[arguments.last] if node.name == :fetch && arguments.size == 2
      read_key = key
      key = rest_input(receiver, key)
      return default || nil_fact if key.nil?
      return key if key.is_a?(ValueFact)

      if @parameters.rest.is_a?(Prism::RestParameterNode) && @parameters.rest.name.to_s == receiver.summary.fetch('local')
        return unless key.is_a?(Integer)

        leading = @parameters.requireds.size + @parameters.optionals.size
        trailing = @parameters.posts.size
        slot = { 'position' => key + (key.negative? ? -trailing : leading), 'leading' => leading, 'trailing' => trailing }
      elsif key.is_a?(String) && @parameters.keywords.none? { |param| param.name.to_s == key }
        slot = { 'position' => key }
      end
      return unless slot

      slot['default'] = default.to_h if default&.exact
      fact = ValueFact.new(kind: :unknown, exact: false, origin: :rest_element, summary: slot)
      @rest_writes[fact] = RestWrite.new(receiver, :read, [], read_key) if read_key.is_a?(Integer) && @rest_writes&.key?(receiver)
      fact
    end

    def rest_key(node)
      case node
      when Prism::IntegerNode then node.value
      when Prism::SymbolNode then node.unescaped
      else
        fact = @value_facts[node]
        return unless fact&.exact && fact.values.one?

        return fact.values.first if fact.kind == :symbol_set

        fact.values.first.to_i if fact.kind == :integer_set
      end
    end

    def rest_input(receiver, key)
      return key unless @rest_writes&.key?(receiver)

      @rest_reads ||= {}.compare_by_identity
      value = prior_rest_input(receiver, key)
      @rest_reads[receiver] = [key, value]
      value
    end

    def prior_rest_input(receiver, key)
      while (entry = @rest_writes[receiver])
        cached = @rest_reads[receiver]
        return cached.last if cached && cached.first == key

        @rest_steps += 1
        return ValueFact.unknown(:rest_read_budget) if @rest_steps > @max_steps

        receiver = entry.receiver
        name = entry.name
        args = entry.arguments
        case name
        when :[]=, :store
          return @value_facts[args.last] if args.size == 2 && entry.key == key
        when :clear then return
        when :delete then return if entry.key == key
        when :replace, :merge!, :update
          if args.first.is_a?(Prism::HashNode) || args.first.is_a?(Prism::KeywordHashNode)
            pair = args.first.elements.reverse_each.find { |item| item.is_a?(Prism::AssocNode) && rest_key(item.key) == key }
            return @value_facts[pair.value] if pair
          elsif args.first.is_a?(Prism::ArrayNode) && key.is_a?(Integer)
            elements = args.first.elements
            return @value_facts[elements[key]] if (-elements.size...elements.size).cover?(key)
          end
          return if name == :replace && (args.first.is_a?(Prism::ArrayNode) || args.first.is_a?(Prism::HashNode))
        when :<<, :push, :append
          next unless key.is_a?(Integer) && key.negative?

          return @value_facts[args[key]] if key >= -args.size

          key += args.size
        when :prepend, :unshift
          next unless key.is_a?(Integer) && !key.negative?

          return @value_facts[args[key]] if key < args.size

          key -= args.size
        when :shift, :pop
          next unless key.is_a?(Integer) && key.negative? == (name == :pop)

          count = args.empty? ? 1 : rest_key(args.first)
          key += name == :pop ? -count : count if count.is_a?(Integer)
        when :reverse! then key = -key - 1 if key.is_a?(Integer)
        end
      end
      key
    end

    def copy_rest(receiver)
      copy = receiver.dup
      @rest_writes[copy] = @rest_writes[receiver] if @rest_writes&.key?(receiver)
      copy
    end

    def rest_after_arguments(node, receiver)
      return receiver unless @rest_writes && node.receiver.is_a?(Prism::LocalVariableReadNode)

      current = candidate = @locals[node.receiver.name]
      until current.equal?(receiver)
        consume_step!
        entry = @rest_writes[current]
        return receiver unless entry

        current = entry.receiver
      end
      candidate
    end

    def record_rest_write(receiver, name, args, block = nil, conditional: false)
      if SEND_CALLS.include?(name) && (selector = literal_key(args.first))
        name = selector.last.to_sym
        args = args.drop(1)
      end
      if block && %i[delete_if keep_if reject! select! filter!].include?(name)
        name = @parameters.rest.respond_to?(:name) && @parameters.rest.name.to_s == receiver.summary['local'] ? :filtered_array : :clear
        conditional = true
      end
      conditional = true if block && %i[update merge!].include?(name)
      args = expand_rest_literals(args) if args.any?(Prism::SplatNode)
      if args.one? && args.first.is_a?(Prism::SplatNode) && %i[append push prepend unshift].include?(name)
        source = @value_facts[args.first.expression]
      elsif args.one? && %i[replace concat].include?(name)
        source = @value_facts[args.first]
      end
      related = source && rest_parameter?(source) && source.summary == receiver.summary
      replaces = name == :replace || (name == :concat && @rest_writes&.[](receiver)&.name == :clear)
      if related && replaces
        updated = copy_rest(source)
      else
        name = :repeat if related && @rest_writes&.[](source).equal?(@rest_writes&.[](receiver))
        updated = receiver.dup
        (@rest_writes ||= {}.compare_by_identity)[updated] = RestWrite.new(receiver, name, args, rest_key(args.first))
      end
      updated = uncertain_join(:conditional_rest_write, [receiver, updated]) if conditional
      @locals.transform_values! { |value| value.equal?(receiver) ? updated : value }
      updated
    end

    def expand_rest_literals(elements)
      elements.flat_map do |element|
        next element unless element.is_a?(Prism::SplatNode) && element.expression.is_a?(Prism::ArrayNode)

        element.expression.elements
      end
    end

    def conditional_rest_write(node, receiver)
      args = node.arguments&.arguments
      return unless args&.one? && (key = rest_key(args.first))

      old = rest_input(receiver, key)
      known = old.is_a?(ValueFact) && old.exact && (old.kind == :nil || (!old.nilable && (old.kind != :boolean || old.values.one?)))
      if known
        falsy = old.kind == :nil || (old.kind == :boolean && old.values == ['false'])
        return unless falsy == node.is_a?(Prism::IndexOrWriteNode)
      end
      record_rest_write(receiver, :[]=, [args.first, node.value], conditional: !known)
    end

    def concatenate_strings(receiver_fact, argument)
      argument_fact = current_fact(@value_facts[argument])
      return ValueFact.unknown(:dynamic_string_concat) unless receiver_fact.exact && argument_fact&.exact
      return ValueFact.unknown(:dynamic_string_concat) unless
        [receiver_fact.kind, argument_fact.kind].all? { |kind| %i[string_set symbol_set].include?(kind) }

      values = receiver_fact.values.product(argument_fact.values).map { |left, right| "#{left}#{right}" }
      return ValueFact.unknown(:string_product_budget) if values.length > MAX_ATOMS

      ValueFact.new(kind: :string_set, values: values, origin: :string_concat)
    end

    def literal_name_fact(node)
      value = node.unescaped
      return ValueFact.unknown(:invalid_encoding) unless value.valid_encoding?

      kind = node.is_a?(Prism::SymbolNode) ? :symbol_set : :string_set
      fact = ValueFact.new(kind: kind, values: [value], origin: :literal)
      @frozen_facts[fact] = true if node.is_a?(Prism::StringNode) && node.frozen?
      fact
    end

    def evaluate_interpolated(node)
      parts = node.parts.map do |part|
        fact = evaluate(part)
        fact.values if fact.exact && %i[string_set symbol_set].include?(fact.kind)
      end
      return ValueFact.unknown(:dynamic_interpolation) if parts.any?(&:nil?)

      values = parts.reduce(['']) do |prefixes, suffixes|
        next [] if prefixes.length * suffixes.length > MAX_ATOMS

        prefixes.product(suffixes).map { |prefix, suffix| "#{prefix}#{suffix}" }
      end
      return ValueFact.unknown(:string_product_budget) if values.empty? || values.length > MAX_ATOMS

      ValueFact.new(kind: :string_set, values: values, origin: :interpolation)
    end

    def transparent_wrapper?(node)
      node.receiver && constant_name(node.receiver) == 'T' && %i[let cast must unsafe].include?(node.name)
    end

    def transparent_wrapper(node)
      argument = Array(node.arguments&.arguments).first
      argument ? (@value_facts[argument] || evaluate(argument)) : ValueFact.unknown(:wrapper_argument)
    end

    def evaluate_return(node)
      argument = Array(node.arguments&.arguments).first
      value = argument ? evaluate(argument) : nil_fact
      return value if transfer?(value)

      @return_facts << value
      ControlTransfer.new(kind: :return, fact: value)
    end

    def evaluate_transfer(node, kind)
      argument = Array(node.arguments&.arguments).first
      value = argument ? evaluate(argument) : nil_fact
      return value if transfer?(value)

      ControlTransfer.new(kind: kind, fact: value)
    end

    def evaluate_array(node)
      elements = node.elements

      element_facts = elements.map do |element|
        fact = evaluate(element)
        return fact if transfer?(fact)

        fact
      end
      if node.contains_splat?
        if @rest_names && @parameters.rest.is_a?(Prism::RestParameterNode)
          splats = elements.grep(Prism::SplatNode)
          if splats.size > 1
            elements = expand_rest_literals(elements)
            splats = elements.grep(Prism::SplatNode)
          end
          rest = @value_facts[splats.first.expression] if splats.any?
          repeated = elements.size == splats.size && splats.all? { |item| @value_facts[item.expression].equal?(rest) }
          if (splats.one? || repeated) && rest_parameter?(rest) && @parameters.rest.name.to_s == rest.summary['local']
            copy = rest.dup
            (@rest_writes ||= {}.compare_by_identity)[copy] = RestWrite.new(rest, :array, elements, nil)
            return copy
          end
        end
        return ValueFact.unknown(:array_splat)
      end
      return ValueFact.unknown(:array_budget) if elements.length > MAX_ATOMS

      entries = element_facts.each_with_index.to_h { |fact, index| [index.to_s, fact] }
      container = ValueFact.new(kind: :container, exact: true, origin: :literal_array,
                                summary: {
                                  'type' => 'array',
                                  'size' => elements.length,
                                  'entries' => entries.transform_values(&:to_h),
                                  'element_fact' => join_facts(element_facts).to_h
                                })
      track_container(container, entries, element_facts)
    end

    def evaluate_hash(node)
      elements = node.elements
      return ValueFact.unknown(:hash_budget) if elements.length > MAX_ATOMS

      complete = true
      entries = { 'symbol' => {}, 'string' => {} }
      elements.each do |element|
        unless element.is_a?(Prism::AssocNode)
          complete = false
          evaluate_children(element)
          next
        end

        key = literal_key(element.key)
        value = evaluate(element.value)
        return value if transfer?(value)

        unless key
          complete = false
          evaluate(element.key)
          next
        end

        kind, key_value = key
        entries.fetch(kind)[key_value] = value
      end
      summary_entries = entries.transform_values { |values| values.transform_values(&:to_h) }
      container = ValueFact.new(kind: :container, exact: complete, origin: :literal_hash,
                                summary: { 'type' => 'hash', 'size' => elements.length, 'entries' => summary_entries })
      track_container(container, entries, entries.values.flat_map(&:values))
    end

    def record_super_locals(node)
      locals = @locals
      @block_scopes&.reverse_each { |block, outer| locals = outer.merge(locals.except(*block.locals)) }
      (@super_locals ||= {}.compare_by_identity)[node] = locals.transform_values { |value| current_fact(value) }
    end

    def evaluate_callable(node, locals: nil)
      (@block_scopes ||= []) << [node, @locals]
      previous_returns = @return_facts
      previous_invalidations = @invalidated_facts
      previous_mutable_constants = @external_mutable_facts
      @invalidated_facts = previous_invalidations.dup
      @return_facts = []
      locals ||= node.locals.empty? ? @locals : @locals.except(*node.locals)
      value, = evaluate_branch(node.body, locals)
      value = return_fact(value)
      ValueFact.new(kind: :callable_set, values: ['block'], exact: true, origin: :literal_callable,
                    summary: { 'return_fact' => value.to_h })
    ensure
      @block_scopes.pop
      @return_facts = previous_returns
      @invalidated_facts = previous_invalidations
      @external_mutable_facts = previous_mutable_constants
    end

    def container_lookup(receiver_fact, arguments)
      return ValueFact.unknown(:not_a_container) unless receiver_fact.kind == :container && receiver_fact.exact

      type = receiver_fact.summary&.fetch('type', nil)
      return array_lookup(receiver_fact, arguments) if type == 'array'
      return hash_lookup(receiver_fact, arguments) if type == 'hash' && arguments.length == 1

      ValueFact.unknown(:unsupported_container_lookup)
    end

    def hash_lookup(receiver_fact, arguments)
      key_fact = current_fact(@value_facts[arguments.first])
      return ValueFact.unknown(:dynamic_container_key) unless
        key_fact&.exact && %i[symbol_set string_set].include?(key_fact.kind)

      kind = key_fact.kind == :symbol_set ? 'symbol' : 'string'
      values = key_fact.values.filter_map { |key| container_entry(receiver_fact, key, kind) }
      return ValueFact.unknown(:missing_container_key) unless values.length == key_fact.values.length

      join_facts(values)
    end

    def array_lookup(receiver_fact, arguments)
      return ValueFact.unknown(:dynamic_container_key) unless arguments.length == 1

      key_fact = current_fact(@value_facts[arguments.first])
      return ValueFact.unknown(:dynamic_container_key) unless key_fact&.exact && key_fact.kind == :integer_set

      values = key_fact.values.filter_map { |key| container_entry(receiver_fact, key) }
      return ValueFact.unknown(:missing_container_key) unless values.length == key_fact.values.length

      join_facts(values)
    end

    def track_container(fact, entries, members)
      @container_entries[fact] = entries
      members.each { |member| track_fact_dependency(member, fact) }
      fact
    end

    def container_entry(fact, key, kind = nil)
      sources = @joined_facts.fetch(fact) { [fact] }
      entries = sources.filter_map do |source|
        entries = @container_entries[source] || source.summary&.fetch('entries', {}) || {}
        entries = entries.fetch(kind, {}) if kind
        entry = entries[key]
        entry.is_a?(Hash) ? ValueFact.from_h(entry) : entry
      end
      join_facts(entries) if entries.size == sources.size
    end

    def callable_result(receiver_fact)
      return ValueFact.unknown(:not_callable) unless receiver_fact.kind == :callable_set

      return_fact = receiver_fact.summary&.fetch('return_fact', nil)
      return_fact.is_a?(Hash) ? ValueFact.from_h(return_fact) : ValueFact.unknown(:unknown_callable_return)
    end

    def reflective_callable(node, receiver_fact)
      argument = Array(node.arguments&.arguments).first
      argument_fact = current_fact(@value_facts[argument])
      return ValueFact.unknown(:dynamic_reflection_name) unless
        argument_fact&.exact && %i[symbol_set string_set].include?(argument_fact.kind)

      receiver_kind = if receiver_fact&.kind == :class_object
                        :constant
                      elsif receiver_fact&.kind == :singleton_class && receiver_fact.exact
                        :singleton_class
                      elsif receiver_fact&.kind == :instance_types
                        :instance
                      elsif node.receiver && !node.receiver.is_a?(Prism::SelfNode) && %i[instance_method public_instance_method].include?(node.name)
                        :unknown
                      else
                        :implicit
                      end
      ValueFact.new(
        kind: :callable_set,
        values: argument_fact.values,
        exact: true,
        origin: :reflection,
        summary: {
          'reflection_kind' => node.name.to_s,
          'receiver_kind' => receiver_kind.to_s,
          'receiver_values' => receiver_fact&.values || []
        }
      )
    end

    def literal_key(node)
      return unless node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)
      return unless node.unescaped.valid_encoding?

      [node.is_a?(Prism::SymbolNode) ? 'symbol' : 'string', node.unescaped]
    end

    def evaluate_unsupported(node)
      return @locals.fetch(:it) if node.type == :it_local_variable_read_node && @locals.key?(:it)

      written_names = local_writes(node)
      written_names.each { |name| @locals[name] = ValueFact.unknown(node.type) }
      evaluate_children(node)
      if MUTATING_INDEX_NODES.include?(node.type)
        receiver = @value_facts[node.receiver]
        if @rest_names && rest_parameter?(receiver)
          if node.is_a?(Prism::IndexOrWriteNode) || node.is_a?(Prism::IndexAndWriteNode)
            conditional_rest_write(node, receiver)
          else
            record_rest_write(receiver, :unknown, [])
          end
        end
        invalidate_mutable_fact(receiver)
      end
      written_names.each { |name| @locals[name] = ValueFact.unknown(node.type) }
      ValueFact.unknown(node.type)
    end

    def evaluate_children(node)
      node.child_nodes.compact.each do |child|
        value = evaluate(child)
        break if transfer?(value)
      end
    end

    def local_writes(node)
      pending = [node]
      names = []
      until pending.empty?
        child = pending.pop
        consume_step!
        names << child.name if LOCAL_WRITE.match?(child.type)
        pending.concat(enclosing_scope_children(child))
      end
      names.uniq
    end

    def invoked_lambda(node)
      return unless node.is_a?(Prism::CallNode) && LAMBDA_CALLS.include?(node.name)

      receiver = node.receiver
      while receiver.is_a?(Prism::ParenthesesNode)
        consume_step!
        body = receiver.body
        return unless body.is_a?(Prism::StatementsNode) && body.body.one?

        receiver = body.body.first
      end
      receiver if receiver.is_a?(Prism::LambdaNode)
    end

    def iteration_parameter(block)
      case block.parameters&.type
      when :numbered_parameters_node
        :_1 if block.parameters.maximum == 1
      when :it_parameters_node
        :it
      when :block_parameters_node
        parameters = block.parameters.parameters
        parameter = parameters&.requireds&.first
        parameter.name if parameter.is_a?(Prism::RequiredParameterNode) && parameters.compact_child_nodes.one?
      end
    end

    def invalidate_block_effects(block, call_receiver, arguments, array_iterator: nil)
      pending = [[block, 0, true]]
      captures = {}
      captured_results = []
      writes = {}
      mutation_receivers = []
      ambiguous_mutation = false
      evaluate_body = false
      until pending.empty?
        node, depth, invoked = pending.pop
        consume_step!
        next if node.is_a?(Prism::LambdaNode) && !invoked

        depth += 1 if node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode)
        if node.is_a?(Prism::ForwardingSuperNode)
          evaluate_body = true
        elsif LOCAL_WRITE.match?(node.type)
          writes[node.name] = true if node.depth >= depth
          evaluate_body = true if node.depth.zero?
        elsif node.is_a?(Prism::LocalVariableReadNode) && node.depth >= depth
          fact = captures[node.name] = @locals[node.name]
          captured_results << node if fact && %i[unknown instance_types class_object container].include?(fact.kind)
        end

        if mutating_node?(node) && node.receiver
          receiver = node.receiver
          if receiver.is_a?(Prism::LocalVariableReadNode) && receiver.depth >= depth
            mutation_receivers << receiver.name
          else
            ambiguous_mutation = true
          end
        end
        lambda = invoked_lambda(node)
        pending << [lambda, depth, true] if lambda
        enclosing_scope_children(node).each do |child|
          pending << [child, depth] unless lambda && child.equal?(node.receiver)
        end
      end

      # A captured variable can change before the block runs. Keep its current value as one possibility.
      locals = {}
      captured_results.each do |read|
        fact = captures[read.name]
        locals[read.name] ||= fact.origin == 'call_result' && !writes.key?(read.name) ? fact : uncertain_join(:block_capture, [fact])
      end
      if array_iterator && (entries = @container_entries[call_receiver]) && (parameter = iteration_parameter(block))
        element = join_facts(entries.values)
        if %i[instance_types class_object container].include?(element.kind)
          locals[parameter] = @native_array_iterators.include?(array_iterator) ? element : uncertain_join(:custom_iterator, [element])
          evaluate_body = true
        end
      end
      evaluate_callable(block, locals: locals) if evaluate_body && block.is_a?(Prism::BlockNode)
      if ambiguous_mutation || mutation_receivers.any? { |name| writes.key?(name) }
        # A block-local receiver can alias a captured value or a yielded argument.
        invalidate_yielded_facts([*captures.values, call_receiver, *@value_facts.values_at(*arguments)])
      else
        mutation_receivers.each { |name| invalidate_mutable_fact(captures[name]) }
      end
      if @rest_names
        mutation_receivers.uniq.each do |name|
          receiver = captures[name]
          record_rest_write(receiver, :unknown, []) if rest_parameter?(receiver)
        end
      end
      captured_results.each { |read| @value_facts[read] ||= locals.fetch(read.name) }
      writes.each_key { |name| @locals[name] = ValueFact.unknown(:block_write) }
    end

    def mutating_node?(node)
      MUTATING_INDEX_NODES.include?(node.type) ||
        (node.is_a?(Prism::CallNode) && mutating_call?(node, node.arguments&.arguments&.first))
    end

    def mutating_call?(node, selector, selector_fact = nil)
      name = node.name
      if SEND_CALLS.include?(name)
        names = selector_fact&.values if selector_fact&.exact && %i[string_set symbol_set].include?(selector_fact.kind)
        names ||= [literal_key(selector)&.last].compact
        return names.empty? || names.any? { |method| mutating_method?(method.to_sym) }
      end

      mutating_method?(name)
    end

    def mutating_method?(name)
      MUTATING_CALLS.include?(name) || (name != :! && name.end_with?('!'))
    end

    def current_fact(fact)
      @invalidated_facts.fetch(fact, fact)
    end

    def mutable_kind?(kind)
      %i[container string_set].include?(kind)
    end

    def track_fact_dependency(source, dependent)
      (@fact_dependents[source] ||= []) << dependent if mutable_kind?(source.kind)
    end

    def invalidate_mutable_fact(fact)
      return unless fact&.exact && mutable_kind?(fact.kind)

      pending = @joined_facts.fetch(fact) { [fact] }.reject { |source| @frozen_facts.key?(source) }
      until pending.empty?
        source = pending.pop
        next if @invalidated_facts.key?(source)

        @invalidated_facts[source] = ValueFact.unknown(:mutated_receiver)
        pending.concat(@fact_dependents[source]) if @fact_dependents.key?(source)
      end
    end

    def invalidate_yielded_facts(pending)
      seen = {}.compare_by_identity
      until pending.empty?
        fact = pending.pop
        next unless fact && !seen.key?(fact)

        consume_step!
        seen[fact] = true
        invalidate_mutable_fact(fact)
        pending.concat(@joined_facts[fact]) if @joined_facts.key?(fact)
        entries = @container_entries[fact]
        next unless entries

        members = fact.summary['type'] == 'hash' ? entries.values.flat_map(&:values) : entries.values
        pending.concat(members)
      end
    end

    def join_transfers(branches)
      kinds = branches.map { |branch| branch[2] }.uniq
      return ControlTransfer.new(kind: :unknown, fact: ValueFact.unknown(:mixed_control_transfer)) unless kinds.one?

      ControlTransfer.new(kind: kinds.first, fact: join_facts(branches.map(&:first).map(&:fact)))
    end

    def transfer?(value)
      value.is_a?(ControlTransfer)
    end

    def return_fact(value)
      normal_value = transfer?(value) ? nil : value
      facts = [*@return_facts, normal_value].compact
      return value.fact if facts.empty? && transfer?(value)
      return facts.first if facts.one?

      join_facts(facts)
    end

    def nil_fact
      ValueFact.new(kind: :nil, exact: true, nilable: true, origin: :implicit_nil)
    end

    def join_facts(facts)
      facts = Array(facts).compact.map { |fact| current_fact(fact) }
      return ValueFact.unknown(:empty_join) if facts.empty?
      return facts.first if facts.all? { |fact| fact.equal?(facts.first) }

      kinds = facts.map(&:kind).uniq
      return join_method_tables(facts) if kinds.include?(:method_table_set) || (kinds.include?(:singleton_class) && !kinds.one?)

      if facts.any? { |fact| fact.kind == :unknown || !fact.exact }
        return ValueFact.new(kind: :singleton_class, exact: false, origin: :branch_join) if facts.all? { |fact| fact.kind == :singleton_class }

        return uncertain_join(:unknown_join, facts)
      end

      return uncertain_join(:mixed_join, facts) unless kinds.one?

      values = facts.flat_map(&:values).uniq.sort
      if values.length > MAX_ATOMS
        return ValueFact.new(kind: :singleton_class, exact: false, origin: :atom_budget) if kinds.first == :singleton_class

        return uncertain_join(:atom_budget, facts)
      end

      fact = ValueFact.new(
        kind: kinds.first,
        values: values,
        exact: true,
        nilable: facts.any?(&:nilable),
        origin: :branch_join,
        summary: joined_summary(facts)
      )
      mutable_kind?(fact.kind) ? track_joined_fact(fact, facts) : fact
    end

    def uncertain_join(reason, facts)
      value = ValueFact.unknown(reason)
      @on_uncertain_join&.call(value, facts)
      value
    end

    def joined_summary(facts)
      summary = facts.first.summary
      return summary if facts.all? { |fact| fact.summary == summary }
      return unless facts.first.kind == :container

      type = summary&.fetch('type', nil)
      { 'type' => type } if type && facts.all? { |fact| fact.summary&.fetch('type', nil) == type }
    end

    def track_joined_fact(fact, inputs)
      sources = {}.compare_by_identity
      inputs.each do |input|
        @joined_facts.fetch(input) { [input] }.each { |source| sources[source] = true }
        return ValueFact.unknown(:atom_budget) if sources.size > MAX_ATOMS
      end
      @joined_facts[fact] = sources.keys
      @on_uncertain_join&.call(fact, @joined_facts[fact]) if @rest_names && fact.kind == :container
      sources.each_key { |source| track_fact_dependency(source, fact) }
      fact
    end

    def join_method_tables(facts)
      tables = facts.flat_map do |fact|
        unless fact.exact && %i[class_object singleton_class method_table_set].include?(fact.kind)
          return ValueFact.new(kind: :method_table_set, exact: false, origin: :unknown_join)
        end
        next fact.summary.fetch('tables') if fact.kind == :method_table_set

        kind = fact.kind == :singleton_class ? 'constant' : 'instance'
        fact.values.map { |owner| [kind, owner] }
      end.uniq.sort
      return ValueFact.new(kind: :method_table_set, exact: false, origin: :atom_budget) if tables.size > MAX_ATOMS

      ValueFact.new(kind: :method_table_set, origin: :branch_join, summary: { 'tables' => tables })
    end

    def reflected_constant(receiver, arguments)
      names = current_fact(@value_facts[arguments.first])
      return ValueFact.unknown(:dynamic_constant) unless names&.exact && %i[symbol_set string_set].include?(names.kind)

      literal_flag = arguments.size == 2 && %i[true_node false_node nil_node].include?(arguments.last.type)
      return ValueFact.unknown(:dynamic_constant) unless arguments.one? || literal_flag
      return ValueFact.unknown(:atom_budget) if receiver.values.size * names.values.size > MAX_ATOMS

      inherit = arguments.one? || arguments.last.is_a?(Prism::TrueNode)
      join_facts(receiver.values.product(names.values).map do |owner, name|
        return ValueFact.unknown(:invalid_constant) unless name.ascii_only? && name.match?(/\A(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*\z/)
        return ValueFact.unknown(:invalid_constant) if names.kind == :symbol_set && name.include?('::')

        @const_get_lookup.call(owner, name, inherit)
      end)
    end

    def constant_value(node)
      name = constant_name(node)
      return dynamic_constant_value(node) unless name

      @constant_facts[name] || external_constant_fact(@constant_lookup&.call(name)) ||
        ValueFact.new(kind: :class_object, values: [@constant_resolver.call(name)], origin: :constant)
    end

    def dynamic_constant_value(node)
      parent = evaluate(node.parent)
      return parent if transfer?(parent)
      return ValueFact.unknown(:dynamic_constant) unless @constant_lookup && parent.exact_class_object?

      join_facts(parent.values.map { |owner| external_constant_fact(@constant_lookup.call("::#{owner}::#{node.name}")) })
    end

    def external_constant_fact(fact)
      return fact unless fact&.exact && mutable_kind?(fact.kind)
      return ValueFact.unknown(:namespace_mutation) unless @external_mutable_facts

      @external_mutable_facts[fact] = true
      fact
    end

    def assign_constant(node)
      value = evaluate(node.value)
      return value if transfer?(value)

      @constant_facts[node.name.to_s] = value if @allow_constant_writes
      value
    end

    def constant_name(node)
      case node
      when Prism::ConstantReadNode
        node.name.to_s
      when Prism::ConstantPathNode
        prefix = node.parent ? constant_name(node.parent) : ''
        [prefix, node.name.to_s].join('::') if prefix
      end
    end

    def consume_step!
      @steps += 1
      raise StepBudgetExceeded if @steps > @max_steps
    end
  end
end
