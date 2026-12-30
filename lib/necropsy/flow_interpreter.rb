# frozen_string_literal: true

require 'prism'
require_relative 'flow_interpreter/callables'
require_relative 'flow_interpreter/container_writes'
require_relative 'flow_interpreter/definition_captures'
require_relative 'flow_interpreter/rest_arguments'

module Necropsy
  class FlowInterpreter
    DEFAULT_MAX_STEPS = 512
    MAX_LOCAL_VISITS = DEFAULT_MAX_STEPS**2
    MAX_ATOMS = 8
    # Prism distinguishes implicit it reads from an ordinary local named it.
    IT_PARAMETER = :'<it>'
    REFLECTIVE_CALLS = %i[method public_method instance_method public_instance_method].freeze
    SEND_CALLS = %i[send public_send __send__].freeze
    LAMBDA_CALLS = %i[call [] === yield].freeze
    COPY_OR_IDENTITY = %i[itself dup clone].freeze
    ARRAY_ITERATORS = %i[each map collect filter filter_map reject select flat_map reverse_each].freeze
    ARRAY_READERS = %i[first last].freeze
    ARRAY_METHODS = (ARRAY_ITERATORS + ARRAY_READERS).freeze
    CONTAINER_COPY_HOOKS = { dup: :initialize_dup, clone: :initialize_clone }.freeze
    CONTAINER_READERS = %i[[] fetch dig values_at].freeze
    LITERAL_ARRAY_TRANSFORMS = %i[itself reverse].freeze
    CONTAINER_METHODS = [
      :tap, *CONTAINER_READERS, *CONTAINER_COPY_HOOKS.keys, *CONTAINER_COPY_HOOKS.values, :initialize_copy, *LITERAL_ARRAY_TRANSFORMS
    ].freeze
    MUTATING_CALLS = %i[
      []= << append bytesplice clear compare_by_identity concat default= default_proc= delete delete_at
      define_singleton_method delete_if extend fill force_encoding insert instance_eval instance_exec keep_if
      pop prepend push rehash replace setbyte shift singleton_class store unshift update
    ].freeze
    MUTATING_INDEX_NODES = %i[index_and_write_node index_operator_write_node index_or_write_node index_target_node].freeze
    LOCAL_WRITE = /\Alocal_variable_(?:.+_)?(?:write|target)_node\z/
    class StepBudgetExceeded < StandardError; end
    ControlTransfer = Data.define(:kind, :fact)
    RescueScope = Data.define(:writes, :exceptions)

    def self.mutating_method?(name)
      MUTATING_CALLS.include?(name) || (name != :! && name.end_with?('!'))
    end

    def initialize(constant_resolver:, max_steps: nil, constant_facts: {}, allow_constant_writes: true,
                   constant_lookup: nil, const_get_lookup: nil, on_uncertain_join: nil, native_array_iterators: ARRAY_METHODS, native_raise: true,
                   native_lambda: true, core_container_overrides: {})
      @constant_resolver = constant_resolver
      @constant_lookup = constant_lookup
      @const_get_lookup = const_get_lookup
      @on_uncertain_join = on_uncertain_join
      @native_array_methods = native_array_iterators
      @core_container_overrides = core_container_overrides
      @native_raise = native_raise
      @native_lambda = native_lambda
      @fixed_budget = !max_steps.nil?
      @max_steps = @fixed_budget ? Integer(max_steps) : DEFAULT_MAX_STEPS
      @initial_constant_facts = constant_facts.transform_keys(&:to_s)
      @allow_constant_writes = allow_constant_writes
    end

    def analyze(body, parameters: nil, captures: nil, parameter_owner: nil)
      @parameter_owner = parameter_owner
      @captures = captures
      @definition_capture_input = captures&.definition_captures
      @locals = {}
      @capture_changes = @definition_capture_reads = @receiver_choices = @rescue_scope = nil
      @generated_capture_writes = @generated_definition_depth = nil
      @unbound_locals = nil
      @parameters = parameters
      @rest_names = if parameters.is_a?(Prism::ParametersNode) && (parameters.rest || parameters.keyword_rest)
                      [parameters.rest, parameters.keyword_rest].filter_map { |rest| rest.name if rest.respond_to?(:name) }
                    end
      @rest_names&.each { |name| @locals[name] = unbound_local(name) }
      @rest_writes = @rest_reads = nil
      @lambda_arguments = @stored_lambdas = @callable_returns = @yielded_arguments = nil
      @reads_capture = @replaying = @invocation_values = @invocation_receivers = nil
      @possible_override = @callable_overrides = @callable_return_calls = nil
      @rest_steps = 0
      @invalidated_facts = {}.compare_by_identity
      @frozen_facts = {}.compare_by_identity
      @fact_dependents = {}.compare_by_identity
      @joined_facts = {}.compare_by_identity
      @container_entries = {}.compare_by_identity
      @literal_containers = @literal_overrides = @literal_tables = nil
      @block_effects = nil
      @receiver_facts = {}.compare_by_identity
      @value_facts = {}.compare_by_identity
      @super_locals = nil
      @issues = []
      @return_facts = []
      @constant_facts = @initial_constant_facts.dup
      @external_mutable_facts = {}.compare_by_identity
      @steps = 0
      @evaluated_nodes = 0
      @local_visits = 0
      begin
        result = return_fact(evaluate(body))
        readers = returned_reader_values(result) if @literal_overrides
      rescue StepBudgetExceeded
        result = ValueFact.unknown(:step_budget)
        result = uncertain_join(:step_budget, @return_facts.map { |fact| current_fact(fact) } << result) if @return_facts.any?
        @issues << 'step_budget'
        conversion_facts = recover_conversion_facts(body)
      end
      yield @return_facts if block_given? && @return_facts.any?
      merge_invocation_facts(@value_facts, @invocation_values) if @invocation_values
      merge_invocation_facts(@receiver_facts, @invocation_receivers) if @invocation_receivers
      FlowResult.new(
        receiver_facts: @receiver_facts,
        value_facts: @value_facts,
        conversion_facts: conversion_facts,
        callable_return_calls: @callable_return_calls,
        super_locals: @super_locals,
        rest_writes: @rest_writes,
        literal_containers: @literal_containers,
        definition_captures: definition_captures,
        returned_readers: readers,
        return_fact: result,
        issues: @issues,
        steps: @steps,
        constant_facts: @constant_facts
      )
    end

    private

    # shortcut: recover stable bindings from completed statements, until exhausted flow can resume.
    def recover_conversion_facts(body)
      body = body.statements if body.is_a?(Prism::ProgramNode)
      remaining = @fixed_budget ? @max_steps : MAX_LOCAL_VISITS
      return unless body.is_a?(Prism::StatementsNode) && body.body.size <= remaining

      bindings = {}
      body.body.each do |node|
        next unless node.is_a?(Prism::LocalVariableWriteNode) && node.depth.zero?

        fact = @value_facts[node]
        bindings[node.name] = node if fact&.exact_instance_types? || fact&.exact_class_object? || fact&.origin == 'call_result'
      end
      return if bindings.empty?

      reads = []
      pending = [[body, 0]]
      until pending.empty?
        node, depth = pending.pop
        remaining -= 1
        depth += 1 if node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode)
        if LOCAL_WRITE.match?(node.type) && node.depth == depth && !node.equal?(bindings[node.name])
          bindings.delete(node.name)
          return if bindings.empty?
        elsif node.is_a?(Prism::LocalVariableReadNode) && node.depth == depth && !@value_facts.key?(node)
          reads << node if bindings.key?(node.name)
        elsif node.is_a?(Prism::CallNode) && %i[binding eval].include?(node.name)
          return
        end
        children = enclosing_scope_children(node)
        return if pending.size + children.size > remaining

        children.reverse_each { |child| pending << [child, depth] }
      end
      reads.each_with_object({}.compare_by_identity) do |read, facts|
        write = bindings[read.name]
        facts[read] = @value_facts.fetch(write) if write && write.location.end_offset <= read.location.start_offset
      end
    end

    def evaluate(node)
      return ValueFact.unknown(:missing_value) unless node

      consume_step!
      value = case node
              when Prism::ProgramNode, Prism::EmbeddedStatementsNode
                evaluate(node.statements)
              when Prism::EmbeddedVariableNode
                evaluate(node.variable)
              when Prism::StatementsNode
                evaluate_statements(node)
              when Prism::ClassNode, Prism::ModuleNode, Prism::DefNode, Prism::SingletonClassNode
                evaluate_declaration(node)
              when Prism::ParenthesesNode
                evaluate(node.body)
              when Prism::BeginNode
                evaluate_begin(node)
              when Prism::RescueModifierNode
                evaluate_rescue(node.expression, node.rescue_expression)
              when Prism::RescueNode
                node.exceptions.each { |exception| evaluate(exception) }
                evaluate(node.statements)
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
                current = @locals.fetch(node.name) { read_local(node) }
                right = evaluate_branch(node.value)
                join_branch_results([[current, @locals.dup, nil], right])
                updated = right.last ? current : uncertain_join(node.type, [current, right.first])
                record_captured_assignment(node.name, node.depth, right.first) unless right.last
                @locals[node.name] = updated
              when Prism::LocalVariableWriteNode
                assign_local(node)
              when Prism::LocalVariableReadNode
                @reads_capture = true if node.depth.positive?
                @locals.fetch(node.name) { read_local(node) }
              when Prism::ImplicitNode
                evaluate(node.value)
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
      @evaluated_nodes += 1 unless @value_facts.key?(node)
      @value_facts[node] = transfer?(value) ? value.fact : value
      (@invocation_values[node] ||= []) << @value_facts[node] if @replaying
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

        if node.is_a?(Prism::DefNode)
          record_literal_override(value, node.name, node)
        elsif node.is_a?(Prism::SingletonClassNode)
          record_literal_override(value, nil)
        end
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

    def evaluate_begin(node)
      return evaluate(node.statements) unless node.rescue_clause || node.ensure_clause

      evaluate_rescue(node.statements, node.rescue_clause, node.else_clause, cleanup: node.ensure_clause)
    end

    def evaluate_rescue(body, handler, alternative = nil, cleanup: nil)
      outer = @rescue_scope
      @rescue_scope = RescueScope.new({}, [])
      normal = evaluate_branch(body)
      inputs = join_locals([@locals, normal[1]], uncertain: true)
      exceptions = @rescue_scope.exceptions
      merge_rescue_writes(inputs, outer)
      @rescue_scope = cleanup ? RescueScope.new({}, []) : outer
      branches = [alternative && !normal.last ? evaluate_branch(alternative, normal[1]) : normal]
      while handler
        locals = inputs
        if handler.is_a?(Prism::RescueNode) && handler.reference.is_a?(Prism::LocalVariableTargetNode)
          locals = locals.merge(handler.reference.name => uncertain_join(:rescued_exception, exceptions))
        end
        branches << evaluate_branch(handler, locals)
        handler = handler.is_a?(Prism::RescueNode) ? handler.subsequent : nil
      end
      result = join_branch_results(branches, uncertain: true)
      return result unless cleanup

      normal_locals = @locals
      exits = join_locals([inputs, *branches.map { |branch| branch[1] }], uncertain: true)
      merge_rescue_writes(exits, outer)
      @rescue_scope = outer
      @locals = exits.dup
      final = evaluate(cleanup.statements)
      # Ensure sees exceptional exits, but only its own writes flow back into normal execution.
      normal_locals.each { |name, value| @locals[name] = value if @locals[name].equal?(exits[name]) }
      transfer?(final) ? final : result
    end

    def merge_rescue_writes(locals, outer)
      outer&.exceptions&.concat(@rescue_scope.exceptions)
      @rescue_scope.writes.each do |binding, values|
        (outer.writes[binding] ||= []).concat(values) if outer
        name = binding.last
        next unless binding == capture_binding(name, capture_depth(name))

        # A call can raise between two writes to the same local.
        locals[name] = possible_assignment(:rescue_write, [locals[name], *values].compact)
      end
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
      node.conditions.each_with_index do |condition, index|
        if index.zero?
          value = evaluate(condition)
          return value if transfer?(value)
        else
          # A previous match skips all remaining conditions in this clause.
          alternative = evaluate_branch(condition)
          break if alternative.last

          join_branch_results([implicit_branch, alternative])
        end
      end
      evaluate(node.statements)
    end

    def evaluate_branch(branch, locals = @locals)
      previous = @locals
      possible_override = @possible_override
      @possible_override = true
      count_local_visits(locals)
      @locals = locals.dup
      value = block_given? ? yield : evaluate(branch)
      [value, @locals, transfer?(value) ? value.kind : nil]
    ensure
      @locals = previous
      @possible_override = possible_override
    end

    def implicit_branch
      [nil_fact, @locals.dup, nil]
    end

    def join_branch_results(branches, uncertain: false)
      normal_branches = branches.reject { |branch| branch[2] }
      return join_transfers(branches) if normal_branches.empty?

      values = normal_branches.map(&:first)
      @locals = join_locals(normal_branches.map { |branch| branch[1] }, uncertain: uncertain)
      join_facts(values)
    end

    def join_locals(branches, uncertain:)
      if branches.size > 2
        # A large case can introduce a different local in every arm.
        inputs = {}
        branches.each { |branch| branch.each { |name, value| (inputs[name] ||= []) << value } }
        inputs.each do |name, values|
          values << missing_local(name) if values.size < branches.size
          inputs[name] = join_local_values(values, uncertain)
        end
        return inputs
      end

      joined = branches.first.dup
      branches.drop(1).each { |locals| joined.merge!(locals) }
      joined.each do |name, value|
        if branches.all? { |locals| locals[name].equal?(value) }
          joined[name] = current_fact(value)
          next
        end

        inputs = branches.map { |locals| locals.fetch(name) { missing_local(name) } }
        joined[name] = join_local_values(inputs, uncertain)
      end
      joined
    end

    def join_local_values(inputs, uncertain)
      changed = uncertain && inputs.any? { |input| !input.equal?(inputs.first) }
      changed ? possible_assignment(:rescue_write, inputs) : join_facts(inputs)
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

    def missing_local(name)
      return ValueFact.unknown(:branch_unbound) if !@parameters || @block_scopes&.any? { |block, _| block.locals.include?(name) }

      unbound_local(name)
    end

    def read_local(node, depth: @block_scopes&.length || 0)
      return ValueFact.unknown(:block_local) if node.depth < depth
      return unbound_local(node.name) if node.depth == depth || !@captures

      captured = @definition_capture_input&.reads&.[](node)
      return definition_capture_fact(captured) if captured

      fact = @captures.fact_for(node)
      fact && !%w[unbound_local rest_element].include?(fact.origin) ? fact : ValueFact.unknown(:captured_local)
    end

    def read_implicit_it
      return unbound_local(IT_PARAMETER) if @parameters&.type == :it_parameters_node && !@block_scopes&.any?

      ValueFact.unknown(:block_local)
    end

    def unbound_local(name)
      @unbound_locals ||= {}
      @unbound_locals[name] ||= begin
        summary = { 'local' => name.to_s }
        summary['parameter_owner'] = @parameter_owner if @parameter_owner
        ValueFact.new(kind: :unknown, exact: false, origin: :unbound_local, summary: summary)
      end
    end

    def assign_local(node)
      value = evaluate(node.value)
      return value if transfer?(value)

      record_captured_assignment(node.name, node.depth, value)
      @locals[node.name] = value
      value
    end

    def evaluate_call(node)
      return evaluate_callable(node.block) if @lambda_arguments&.key?(node.block)

      lambda = invoked_lambda(node)
      receiver_fact = evaluate(node.receiver) if node.receiver && !lambda
      return receiver_fact if transfer?(receiver_fact)

      if node.safe_navigation? && receiver_fact
        return receiver_fact if receiver_fact.kind == :nil && receiver_fact.exact

        if (node.arguments || node.block) && (!receiver_fact.exact || receiver_fact.nilable)
          result, locals, transfer = evaluate_branch(node) { evaluate_invocation(node, receiver_fact, lambda) }
          return nil_fact if transfer

          @locals = join_locals([@locals, locals], uncertain: false)
          return result
        end
      end

      evaluate_invocation(node, receiver_fact, lambda)
    end

    def evaluate_invocation(node, receiver_fact, lambda)
      arguments = Array(node.arguments&.arguments)
      bindings = @yielded_arguments&.delete(node)
      arguments.each do |argument|
        if bindings
          argument_fact, bindings = evaluate_branch(argument, bindings)
        else
          argument_fact = evaluate(argument)
        end
        return argument_fact if transfer?(argument_fact)
      end
      if node.block.is_a?(Prism::BlockArgumentNode) && node.block.expression
        block_fact = evaluate(node.block.expression)
        return block_fact if transfer?(block_fact)
      end
      if lambda
        updates = {}.compare_by_identity
        (@lambda_arguments ||= {}.compare_by_identity)[lambda] = [arguments, updates]
        receiver_fact = evaluate(node.receiver)
        writes = invalidate_block_effects(lambda, nil, arguments, updates: updates)
        apply_block_writes(writes)
      end
      receiver_fact = current_fact(receiver_fact)
      if node.receiver
        @receiver_facts[node.receiver] = receiver_fact
        (@invocation_receivers[node.receiver] ||= []) << receiver_fact if @replaying
      end
      if node.block.is_a?(Prism::BlockNode)
        if arguments.empty?
          iterator = node.name if node.receiver.is_a?(Prism::ArrayNode) && ARRAY_ITERATORS.include?(node.name)
          iterator = :tap if node.name == :tap && receiver_fact
        end
        declaration = {} if generated_method_call?(node, arguments)
        lambda_kind = native_lambda?(node) ? :native : :overridden if node.name == :lambda
        updated = invalidate_block_effects(
          node.block, receiver_fact, arguments, iterator: iterator, declaration: declaration, lambda_kind: lambda_kind
        )
        return updated if lambda_kind == :native

        if iterator == :tap
          return container_read(receiver_fact, :tap, updated || current_fact(receiver_fact), block: node.block) if receiver_fact.readable_container?

          return uncertain_join(:call_result, [updated || receiver_fact])
        end
      end
      return callable_result(receiver_fact) if lambda

      if literal_callable?(receiver_fact) &&
         (LAMBDA_CALLS.include?(node.name) || (arguments.empty? && COPY_OR_IDENTITY.include?(node.name)))
        choices = @joined_facts[receiver_fact]
        return invoke_joined_callable(node, receiver_fact, choices, arguments) if choices

        return invoke_callable(node, receiver_fact, arguments)
      end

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
      if arguments.empty? && COPY_OR_IDENTITY.include?(node.name) && receiver_fact && receiver_fact.kind != :container
        return uncertain_join(:call_result, [receiver_fact])
      end

      if arguments.empty? && !node.block && CONTAINER_COPY_HOOKS.key?(node.name)
        copied = copy_literal_container(receiver_fact, node.name)
        return copied if copied
      end

      if arguments.empty? && !node.block && LITERAL_ARRAY_TRANSFORMS.include?(node.name) && native_literal_array_method?(receiver_fact, node.name)
        return receiver_fact if node.name == :itself

        return reverse_literal_array(receiver_fact)
      end

      if node.name == :singleton_class && arguments.empty?
        literal_container_targets(receiver_fact).each do |source|
          overrides = literal_override_table(source)
          # An exposed singleton class can replace these methods through another receiver.
          LITERAL_ARRAY_TRANSFORMS.each { |name| overrides[name] ||= [] } if source.summary['type'] == 'array'
        end
        if receiver_fact&.readable_container?
          table = ValueFact.new(kind: :singleton_class, exact: false, origin: :singleton_class)
          (@literal_tables ||= {}.compare_by_identity)[table] = receiver_fact
          return table
        end
      end

      target = @literal_tables&.[](receiver_fact) if node.name == :define_method
      if (target || node.name == :define_singleton_method) && record_literal_method_call(target || receiver_fact, node, arguments)
        return ValueFact.unknown(:call_result)
      end

      table_change = literal_hash_table_change(node, receiver_fact, arguments)
      return table_change if table_change

      if mutates
        updated = update_literal_container(receiver_fact, node, arguments) if @literal_containers
        if updated
          return updated if %i[<< append clear concat insert merge! prepend push replace reverse! rotate! unshift update].include?(node.name)
        else
          invalidate_mutable_fact(receiver_fact)
        end
      end
      return current_fact(@value_facts[arguments.last]) if node.attribute_write? && arguments.last

      if node.name == :raise && !node.receiver && @native_raise
        if @rescue_scope && (error = current_fact(@value_facts[arguments.first]))
          error = ValueFact.instance_types(error.values) if error.exact_class_object?
          @rescue_scope.exceptions << error if error.exact_instance_types? || error.origin == 'call_result'
        end
        return ControlTransfer.new(kind: :raise, fact: ValueFact.unknown(:raised))
      end

      if node.name == :freeze && arguments.empty? && !node.block && receiver_fact&.exact &&
         %i[array_node hash_node string_node symbol_node].include?(node.receiver.type)
        @frozen_facts[receiver_fact] = true
        return receiver_fact
      end

      receiver_fact = current_fact(receiver_fact)
      return transparent_wrapper(node) if transparent_wrapper?(node)

      alternative = alternative_call_result(node, receiver_fact, arguments)
      return alternative if alternative

      if arguments.empty? && ARRAY_READERS.include?(node.name) && receiver_fact&.kind == :container && receiver_fact.summary&.[]('type') == 'array'
        return container_read(receiver_fact, node.name, array_endpoint(node.name, receiver_fact))
      end
      return callable_result(receiver_fact) if receiver_fact&.kind == :callable_set && LAMBDA_CALLS.include?(node.name)
      if receiver_fact && CONTAINER_READERS.include?(node.name)
        return container_read(receiver_fact, node.name, container_lookup(receiver_fact, arguments))
      end

      if node.name == :singleton_class && arguments.empty?
        return receiver_fact.with(kind: :singleton_class) if receiver_fact&.kind == :class_object

        return ValueFact.new(kind: :singleton_class, exact: false, origin: :singleton_class)
      end
      return receiver_fact.with(summary: receiver_fact.summary.merge('bound' => true)) if node.name == :bind && receiver_fact&.from_unbound_method?
      return reflective_callable(node, receiver_fact) if REFLECTIVE_CALLS.include?(node.name)
      return reflected_constant(receiver_fact, arguments) if node.name == :const_get && @const_get_lookup && receiver_fact&.exact_class_object?

      if node.name == :new && receiver_fact&.exact_class_object?
        # The graph resolves constructor overrides for each possible class.
        return uncertain_join(:call_result, [ValueFact.unknown(:call_result)]) if receiver_fact.origin == 'possible_collection_input'

        return ValueFact.instance_types(receiver_fact.values)
      end
      return concatenate_strings(receiver_fact, arguments.first) if node.name == :+ && receiver_fact

      ValueFact.unknown(:call_result)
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
        if transfer?(fact)
          @value_facts[part] = ValueFact.unknown(:interpolation_control_transfer)
          return fact
        end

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
      track_container(container, node, entries, element_facts)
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
      track_container(container, node, entries, entries.values.flat_map(&:values))
    end

    def record_super_locals(node)
      locals = @locals
      @block_scopes&.reverse_each { |block, outer| locals = outer.merge(locals.except(*block.locals)) }
      (@super_locals ||= {}.compare_by_identity)[node] = locals.transform_values { |value| current_fact(value) }
    end

    def container_lookup(receiver_fact, arguments, key_fact: current_fact(@value_facts[arguments.first]), captured: false)
      return ValueFact.unknown(:call_result) if receiver_fact.origin == 'call_result'
      return ValueFact.unknown(:not_a_container) unless receiver_fact.readable_container?

      type = receiver_fact.summary&.fetch('type', nil)
      return array_lookup(receiver_fact, arguments, key_fact, captured) if type == 'array'
      return hash_lookup(receiver_fact, key_fact, captured) if type == 'hash' && arguments.one?

      ValueFact.unknown(:unsupported_container_lookup)
    end

    def hash_lookup(receiver_fact, key_fact, captured)
      return ValueFact.unknown(:dynamic_container_key) unless
        key_fact&.exact && %i[symbol_set string_set].include?(key_fact.kind)

      kind = key_fact.kind == :symbol_set ? 'symbol' : 'string'
      values = key_fact.values.filter_map { |key| container_entry(receiver_fact, key, kind, captured: captured) }
      return definition_capture_fact(values) if captured
      return join_facts(values) if nested_container_values?(values, key_fact.values.length)
      return uncertain_join(:call_result, values) unless receiver_fact.exact
      return ValueFact.unknown(:missing_container_key) unless values.length == key_fact.values.length

      join_facts(values)
    end

    def array_endpoint(name, receiver)
      values = array_endpoint_values(name, receiver)
      if @native_array_methods.include?(name) && values.size == container_sources(receiver).size &&
         (values.all?(&:readable_container?) || values.all?(&:exact_class_object?))
        return join_facts(values)
      end

      uncertain_join(:call_result, values)
    end

    def nested_container_values?(values, count)
      values.length == count && values.all?(&:readable_container?)
    end

    def array_endpoint_values(name, receiver)
      container_sources(receiver).flat_map do |source|
        entries = container_entries_for(source)
        next [] if !entries || entries.empty?
        next entries.values unless @native_array_methods.include?(name)

        entries.fetch(name == :first ? '0' : (entries.size - 1).to_s)
      end
    end

    def array_lookup(receiver_fact, arguments, key_fact, captured)
      return ValueFact.unknown(:dynamic_container_key) unless arguments.one? && key_fact&.exact && key_fact.kind == :integer_set

      values = key_fact.values.filter_map { |key| container_entry(receiver_fact, key, captured: captured) }
      return definition_capture_fact(values) if captured
      return join_facts(values) if nested_container_values?(values, key_fact.values.length)
      return uncertain_join(:call_result, values) unless receiver_fact.exact
      return uncertain_join(:call_result, values) if key_fact.values.any? { |key| key.start_with?('-') }
      return ValueFact.unknown(:missing_container_key) unless values.length == key_fact.values.length

      join_facts(values)
    end

    def track_container(fact, literal, entries, members)
      (@literal_containers ||= {}.compare_by_identity)[fact] = literal
      @container_entries[fact] = entries
      members.each { |member| track_fact_dependency(member, fact) }
      fact
    end

    def container_entry(fact, key, kind = nil, captured: false)
      sources = container_sources(fact)
      entries = sources.filter_map do |source|
        entries = container_entries_for(source) || source.summary&.fetch('entries', {}) || {}
        entries = entries.fetch(kind, {}) if kind
        index = !kind && key.start_with?('-') ? (entries.size + key.to_i).to_s : key
        entry = entries[index]
        entry.is_a?(Hash) ? ValueFact.from_h(entry) : entry
      end
      return definition_capture_fact(entries) if captured
      return join_facts(entries) if entries.size == sources.size

      uncertain_join(:missing_container_key, entries) unless entries.empty?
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
      previous_override = @possible_override
      return @locals.fetch(IT_PARAMETER) { read_implicit_it } if node.type == :it_local_variable_read_node

      @possible_override = true if %i[while_node until_node for_node case_match_node].include?(node.type)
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
    ensure
      @possible_override = previous_override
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

    def iteration_parameter(block)
      case block.parameters&.type
      when :numbered_parameters_node
        :_1 if block.parameters.maximum == 1
      when :it_parameters_node
        IT_PARAMETER
      when :block_parameters_node
        parameters = block.parameters.parameters
        parameter = parameters&.requireds&.first
        parameter.name if parameter.is_a?(Prism::RequiredParameterNode) && parameters.compact_child_nodes.one?
      end
    end

    def each_block_effect(block)
      @block_effects ||= {}.compare_by_identity
      if (scan = @block_effects[block])
        effects, first, last, scope_depth = scan
        first.upto(last - 1) do |index|
          consume_step!
          node, depth, effect = effects[index]
          yield node, depth - scope_depth, effect
        end
        return
      end

      effects = []
      pending = [[block, 0, true]]
      until pending.empty?
        node, depth, invoked, first = pending.pop
        if first
          @block_effects[node] = [effects, first, effects.length, depth]
          next
        end

        consume_step!
        next if node.is_a?(Prism::LambdaNode) && !invoked

        if node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode)
          pending << [node, depth, nil, effects.length]
          depth += 1
        end
        lambda = invoked_lambda(node)
        effect = block_effect(node, lambda)
        if effect
          effects << [node, depth, effect]
          yield node, depth, effect
        end
        pending << [lambda, depth, true] if lambda
        enclosing_scope_children(node).each do |child|
          pending << [child, depth] unless lambda && child.equal?(node.receiver)
        end
      end
    end

    def block_effect(node, lambda)
      case node
      when Prism::BreakNode then :break
      when Prism::ForwardingSuperNode, Prism::ReturnNode then :evaluate
      when Prism::DefNode, Prism::SingletonClassNode then :declaration
      when Prism::LocalVariableReadNode then :capture
      else
        if LOCAL_WRITE.match?(node.type)
          :write
        elsif lambda
          :evaluate
        elsif mutating_node?(node) && node.receiver
          :mutation
        elsif node.is_a?(Prism::CallNode) && LAMBDA_CALLS.include?(node.name) && node.receiver.is_a?(Prism::LocalVariableReadNode)
          :invocation
        end
      end
    end

    def invalidate_block_effects(block, call_receiver, arguments, iterator: nil, declaration: nil, updates: nil, lambda_kind: nil)
      invoked = !updates.nil?
      stored = lambda_kind == :native
      captures = {}
      captured_results = []
      writes = {}
      mutation_receivers = []
      breaks = invocations = nil
      ambiguous_mutation = false
      evaluate_body = false
      each_block_effect(block) do |node, depth, effect|
        case effect
        when :break
          if depth == 1 && iterator == :tap
            (breaks ||= []) << node
            evaluate_body = true
          end
        when :evaluate
          evaluate_body = true
        when :write
          (writes[node.name] ||= []) << node if node.depth >= depth
          evaluate_body = true if node.depth.zero?
        when :declaration
          target = enclosing_scope_children(node).first
          if target.is_a?(Prism::LocalVariableReadNode) && target.depth >= depth
            receiver = @locals[target.name]
            next if stored && literal_callable?(receiver)

            name = node.is_a?(Prism::DefNode) ? node.name : nil
            record_literal_override(receiver, name, node, possible: true)
          end
        when :capture
          if node.depth >= depth
            fact = captures[node.name] = @locals[node.name]
            record_definition_capture(node, depth, current_fact(fact), declaration) if declaration
            captured_results << node if fact && %i[unknown instance_types class_object container].include?(fact.kind)
          end
        when :mutation
          receiver = node.receiver
          while receiver.is_a?(Prism::CallNode) && (CONTAINER_READERS.include?(receiver.name) || ARRAY_READERS.include?(receiver.name))
            receiver = receiver.receiver
          end
          if receiver.is_a?(Prism::LocalVariableReadNode) && receiver.depth >= depth
            mutation_receivers << receiver.name
            if !stored && !declaration && node.is_a?(Prism::CallNode) && node.name == :define_singleton_method && receiver.equal?(node.receiver)
              callable = @locals[receiver.name]
              record_literal_method_call(callable, node, Array(node.arguments&.arguments), possible: true) if literal_callable?(callable)
            end
          else
            ambiguous_mutation = true
          end
        when :invocation
          (invocations ||= []) << node if !invoked && invokes_stored_lambda?(node, depth)
        end
      end

      # A captured variable can change before the block runs. Keep its current value as one possibility.
      locals = {}
      captured_results.each do |read|
        fact = captures[read.name]
        locals[read.name] ||= fact.origin == 'call_result' && !writes.key?(read.name) ? fact : uncertain_join(:block_capture, [fact])
      end
      if iterator == :tap && (parameter = iteration_parameter(block))
        locals[parameter] = if call_receiver.readable_container?
                              container_read(call_receiver, :tap, call_receiver)
                            else
                              uncertain_join(:block_capture, [call_receiver])
                            end
        evaluate_body = true
      elsif iterator == :tap && @literal_overrides && container_sources(call_receiver).any? { |source| @literal_overrides[source]&.key?(:tap) }
        evaluate_body = true
      elsif iterator && (entries = @container_entries[call_receiver]) && (parameter = iteration_parameter(block))
        element = join_facts(entries.values)
        if !entries.empty? && %i[instance_types class_object container unknown].include?(element.kind)
          locals[parameter] = @native_array_methods.include?(iterator) ? element : uncertain_join(:custom_iterator, [element])
          evaluate_body = true
        end
      end
      if declaration
        evaluate_generated_block(block) if evaluate_body || !writes.empty? || !mutation_receivers.empty?
        captured_results.each { |read| @value_facts[read] ||= locals.fetch(read.name) }
        return
      end

      invocations&.reverse_each do |call|
        # Only arguments see block parameters. The lambda itself closes over its defining scope.
        (@yielded_arguments ||= {}.compare_by_identity)[call] = @locals.merge(locals.slice(*block.locals)) if call.arguments
        join_branch_results([implicit_branch, evaluate_branch(call)])
      end
      unless invoked
        if (ambiguous_mutation || mutation_receivers.any?) && (iterator == :tap || captures.any? { |_, fact| fact&.readable_container? })
          # A write through a nested reference can affect an alias outside the block.
          @locals.each do |name, fact|
            locals[name] = fact if fact&.readable_container? && !block.locals.include?(name) && !writes.key?(name)
          end
          updates = {}.compare_by_identity
        end
        if updates || stored || evaluate_body || !writes.empty?
          callable = evaluate_callable(block, locals: locals, updates: updates, local_returns: !lambda_kind.nil?, stored: stored)
          include_unmodified_containers(updates) if updates
        end
      end
      if ambiguous_mutation || mutation_receivers.any? { |name| writes.key?(name) }
        # A block-local receiver can alias a captured value or a yielded argument.
        invalidate_yielded_facts([*captures.values, call_receiver, *@value_facts.values_at(*arguments)], updates)
      else
        mutation_receivers.each { |name| invalidate_mutable_fact(captures[name]) unless updates&.key?(captures[name]) }
      end
      @locals.transform_values! { |fact| updates.fetch(fact, fact) } if updates && !updates.empty?
      if @rest_names
        mutation_receivers.uniq.each do |name|
          receiver = captures[name]
          record_rest_write(receiver, :unknown, []) if rest_parameter?(receiver)
        end
      end
      captured_results.each { |read| @value_facts[read] ||= locals.fetch(read.name) }
      return writes if invoked

      apply_block_writes(writes, captures: locals)
      return callable if stored

      result = updates&.[](call_receiver)
      return result unless breaks

      join_facts([result || call_receiver, *@value_facts.values_at(*breaks)])
    end

    def include_unmodified_containers(updates)
      updates.each { |before, after| updates[before] = join_facts([before, after]) }
    end

    def apply_block_writes(writes, captures: nil)
      writes.each do |name, assignments|
        facts = @value_facts.values_at(*assignments).compact.map { |fact| current_fact(fact) }
        capture = captures&.[](name)
        # A later yield can read a value written by an earlier one.
        @on_uncertain_join&.call(capture, facts) if capture&.origin == 'block_capture'
        inputs = [current_fact(@locals[name]), *facts].compact
        @locals[name] = possible_assignment(:block_write, inputs)
      end
    end

    def possible_assignment(reason, inputs)
      inputs = inputs.flat_map { |fact| @receiver_choices[fact] || [fact] } if @receiver_choices
      return join_facts(inputs) if inputs.any? && inputs.all?(&:readable_container?)

      uncertain_join(reason, inputs)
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
        return names.empty? || names.any? { |method| FlowInterpreter.mutating_method?(method.to_sym) }
      end

      FlowInterpreter.mutating_method?(name)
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
      return unless fact && mutable_kind?(fact.kind) && (fact.exact || fact.readable_container?)

      pending = @joined_facts.fetch(fact) { [fact] }.reject { |source| @frozen_facts.key?(source) }
      until pending.empty?
        source = pending.pop
        next if @invalidated_facts.key?(source)

        @invalidated_facts[source] = ValueFact.unknown(:mutated_receiver)
        pending.concat(@fact_dependents[source]) if @fact_dependents.key?(source)
      end
    end

    def invalidate_yielded_facts(pending, updates = nil)
      seen = {}.compare_by_identity
      until pending.empty?
        fact = pending.pop
        next unless fact && !seen.key?(fact) && !updates&.key?(fact)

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

    def join_facts(facts, unknown: :unknown_join)
      facts = Array(facts).compact.map { |fact| current_fact(fact) }
      return ValueFact.unknown(:empty_join) if facts.empty?
      return facts.first if facts.all? { |fact| fact.equal?(facts.first) }

      kinds = facts.map(&:kind).uniq
      return join_method_tables(facts) if kinds.include?(:method_table_set) || (kinds.include?(:singleton_class) && !kinds.one?)

      if facts.any? { |fact| fact.kind == :unknown || !fact.exact }
        return ValueFact.new(kind: :singleton_class, exact: false, origin: :branch_join) if facts.all? { |fact| fact.kind == :singleton_class }

        if facts.all?(&:readable_container?) && (summary = joined_summary(facts))
          joined = ValueFact.new(kind: :container, origin: :container_write, exact: false, summary: summary)
          return track_joined_fact(joined, facts)
        end
        return uncertain_join(unknown, facts)
      end

      return uncertain_join(:mixed_join, facts) unless kinds.one?

      values = facts.flat_map(&:values).uniq.sort
      if values.length > MAX_ATOMS
        return ValueFact.new(kind: :singleton_class, exact: false, origin: :atom_budget) if kinds.first == :singleton_class

        return uncertain_join(:atom_budget, facts)
      end

      summary = joined_summary(facts)
      return uncertain_join(:mixed_join, facts) if kinds.first == :container && !summary

      fact = ValueFact.new(
        kind: kinds.first,
        values: values,
        exact: true,
        nilable: facts.any?(&:nilable),
        origin: :branch_join,
        summary: summary
      )
      return track_joined_fact(fact, facts) if mutable_kind?(fact.kind)
      return track_joined_fact(fact, facts) if fact.kind == :callable_set && facts.all? { |input| literal_callable?(input) }

      fact
    end

    def uncertain_join(reason, facts)
      value = ValueFact.unknown(reason)
      if facts.any? { |fact| fact.readable_container? || fact.origin == 'call_result' }
        facts = facts.uniq(&:object_id) if facts.size > 1
        (@receiver_choices ||= {}.compare_by_identity)[value] = facts
      end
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
        next unless sources.size > MAX_ATOMS
        return fact if fact.kind == :callable_set && fact.summary

        return ValueFact.unknown(:atom_budget)
      end
      @joined_facts[fact] = sources.keys
      @on_uncertain_join&.call(fact, @joined_facts[fact]) if fact.kind == :container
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

    def count_local_visits(locals = @locals)
      @local_visits += locals.size
      raise StepBudgetExceeded if !@fixed_budget && @local_visits > MAX_LOCAL_VISITS
    end

    def consume_step!
      @steps += 1
      return if @steps <= @max_steps
      return if !@fixed_budget && @steps - @evaluated_nodes <= @max_steps

      raise StepBudgetExceeded
    end
  end
end
