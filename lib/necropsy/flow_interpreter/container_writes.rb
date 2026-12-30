# frozen_string_literal: true

module Necropsy
  class FlowInterpreter
    ANY_HASH_WRITER = ''

    private

    def record_literal_override(receiver, name, declaration = nil, possible: false)
      if literal_callable?(receiver) && (LAMBDA_CALLS.include?(name) || COPY_OR_IDENTITY.include?(name))
        return record_callable_override(receiver, name, declaration, possible: possible)
      end

      targets = literal_container_targets(receiver)
      return if targets.empty?

      value = override_expression(name, declaration&.body)
      targets.each do |target|
        overrides = literal_override_table(target)
        values = (overrides[name] ||= [])
        overrides[name] = values | [value] if value
      end
      true
    end

    def record_literal_method_call(receiver, node, arguments, possible: false)
      name = literal_key(arguments.first)&.last&.to_sym
      return unless name

      body = node.block
      body = body.expression if body.is_a?(Prism::BlockArgumentNode)
      declaration = body if body.is_a?(Prism::BlockNode) || body.is_a?(Prism::LambdaNode)
      record_literal_override(receiver, name, declaration, possible: possible)
    end

    def literal_container_targets(receiver)
      return [] unless @literal_containers
      return [receiver] if @literal_containers.key?(receiver)

      inputs = @joined_facts[receiver] || @receiver_choices&.[](receiver)
      return [] unless inputs

      pending = inputs.dup
      seen = {}.compare_by_identity
      targets = []
      until pending.empty?
        target = pending.pop
        next if seen.key?(target)

        consume_step!
        seen[target] = true
        if @literal_containers.key?(target)
          targets << target
        elsif (choices = @joined_facts[target] || @receiver_choices&.[](target))
          pending.concat(choices)
        end
      end
      targets
    end

    def override_expression(name, body)
      return unless body.is_a?(Prism::StatementsNode)
      return body if %i[initialize_clone initialize_copy].include?(name)

      result = body.body.last
      result.is_a?(Prism::ReturnNode) ? result.arguments&.arguments&.first : result
    end

    def literal_override_table(receiver)
      return unless @literal_containers&.key?(receiver)

      @literal_overrides ||= {}.compare_by_identity
      @literal_overrides[receiver] ||= {}
    end

    def literal_hash_table_change(node, receiver, arguments)
      return unless %i[alias_method class_eval extend include instance_eval module_eval prepend].include?(node.name)

      table = @literal_tables&.[](receiver)
      target = table
      target = receiver if node.name == :extend || (node.name == :instance_eval && !table)
      return unless target&.readable_container? && target.summary['type'] == 'hash'

      sources = container_sources(target).select { |source| @literal_containers&.key?(source) }
      return if sources.empty?

      mixin = %i[extend include prepend].include?(node.name)
      declarations = if mixin && !arguments.empty?
                       [[ANY_HASH_WRITER]]
                     elsif node.name == :alias_method && arguments.size == 2
                       [[literal_key(arguments.first)&.last&.to_sym]]
                     elsif !mixin && node.name != :alias_method
                       literal_hash_eval_declarations(node, arguments, table)
                     end
      return unless declarations

      sources.each do |source|
        declarations.each { |name, declaration| record_literal_override(source, name, declaration) }
      end
      mixin ? receiver : ValueFact.unknown(:call_result)
    end

    # shortcut: resolve declaration-only blocks until eval statements can be interpreted in the target scope.
    def literal_hash_eval_declarations(node, arguments, table)
      return unless arguments.empty? && node.block.is_a?(Prism::BlockNode)

      body = node.block.body
      return [] unless body
      return unless body.is_a?(Prism::StatementsNode)

      body.body.filter_map do |statement|
        consume_step!
        case statement
        when Prism::DefNode
          return nil if statement.receiver && !statement.receiver.is_a?(Prism::SelfNode)
          next if table && (node.name == :instance_eval || statement.receiver)

          [statement.name, statement]
        when Prism::AliasMethodNode
          next if table && node.name == :instance_eval

          [literal_key(statement.new_name)&.last&.to_sym]
        when Prism::CallNode
          return nil if statement.receiver && !statement.receiver.is_a?(Prism::SelfNode)

          selector = table ? :define_method : :define_singleton_method
          arguments = Array(statement.arguments&.arguments)
          name = literal_key(arguments.first)&.last&.to_sym
          if statement.name == selector && arguments.one? && statement.block.is_a?(Prism::BlockNode)
            [name, statement.block]
          elsif table && statement.name == :alias_method && arguments.size == 2
            [name]
          else
            return nil
          end
        else
          return nil
        end
      end
    end

    def returned_reader_values(result)
      return unless result.readable_container?

      readers = {}
      hash_writers = []
      hash = result.summary['type'] == 'hash'
      container_sources(result).each do |source|
        @literal_overrides[source]&.each do |name, bodies|
          hash_writers << name.to_s if hash && (name.to_s == ANY_HASH_WRITER || self.class.mutating_method?(name))
          next unless %i[[] at dig fetch first last].include?(name)

          values = literal_override_values(bodies).map(&:to_h)
          (readers[name.to_s] ||= []).concat(values) unless values.empty?
        end
      end
      readers.transform_values! { |values| ValueFact.possible_receivers(values) }.compact!
      readers['hash_writers'] = hash_writers.uniq unless hash_writers.empty?
      readers unless readers.empty?
    end

    def literal_override_values(expressions, block = nil)
      Array(expressions).filter_map do |expression|
        if expression.is_a?(Prism::YieldNode)
          next @value_facts[block.body] if block

          expression = expression.arguments&.arguments&.first
        end
        evaluate(expression) if literal_result?(expression)
      end
    end

    def literal_result?(node)
      consume_step!
      case node
      when Prism::ArrayNode then node.elements.size <= MAX_ATOMS && node.elements.all? { |item| literal_result?(item) }
      when Prism::HashNode
        node.elements.size <= MAX_ATOMS && node.elements.all? do |pair|
          pair.is_a?(Prism::AssocNode) && literal_key(pair.key) && literal_result?(pair.value)
        end
      when Prism::CallNode then node.name == :new && !node.block && !node.arguments && !constant_name(node.receiver).nil?
      when Prism::NilNode, Prism::SymbolNode, Prism::StringNode, Prism::IntegerNode, Prism::ConstantReadNode then true
      else false
      end
    end

    def container_read(receiver, name, result, block: nil)
      return result unless receiver.readable_container?

      core = @core_container_overrides&.[](receiver.summary['type'])
      overrides = @literal_overrides && container_sources(receiver).filter_map { |source| @literal_overrides[source] }
      return result unless core&.include?(name) || overrides&.any? { |table| table.key?(name) || table.key?(nil) }

      bodies = overrides&.flat_map { |table| table.fetch(name, []) }&.uniq
      values = literal_override_values(bodies, block)
      return join_facts([result, *values]) if result.readable_container? && values.any? && values.all?(&:readable_container?)

      uncertain_join(:call_result, [result, *values])
    end

    def native_literal_array_method?(receiver, name)
      return false unless @core_container_overrides && receiver&.readable_container?
      return false unless @literal_containers&.[](receiver).is_a?(Prism::ArrayNode)
      return false if @core_container_overrides['array']&.include?(name)

      overrides = @literal_overrides&.[](receiver)
      !overrides&.key?(name) && !overrides&.key?(nil)
    end

    def reverse_literal_array(receiver)
      literal = @literal_containers.fetch(receiver)
      members = @container_entries.fetch(receiver).values.reverse
      entries = members.each_with_index.to_h { |fact, index| [index.to_s, fact] }
      summary = receiver.summary
      summary = summary.merge('entries' => entries.transform_values(&:to_h)) if summary.key?('entries')
      track_container(receiver.with(summary: summary), literal.copy(elements: literal.elements.reverse), entries, members)
    end

    def copy_literal_container(receiver, name)
      return unless @core_container_overrides && receiver&.readable_container?

      if (sources = @joined_facts[receiver])
        copies = sources.map do |source|
          consume_step!
          copy_literal_container(source, name)
        end
        return if copies.include?(nil)

        return join_facts(copies)
      end

      literal = @literal_containers&.[](receiver)
      return unless literal

      type = receiver.summary.fetch('type')
      singleton = @literal_overrides&.[](receiver)
      overrides = @core_container_overrides[type]
      selectors = [name, CONTAINER_COPY_HOOKS.fetch(name), :initialize_copy]
      overridden = overrides&.intersect?(selectors) || singleton&.include?(nil) || singleton&.include?(name)
      values = literal_override_values(singleton&.[](name)) if overridden
      return if overridden && values.empty? && (name != :clone || !singleton)

      entries = @container_entries.fetch(receiver)
      members = type == 'hash' ? entries.values.flat_map(&:values) : entries.values
      copy = track_container(receiver.dup, literal, entries, members)
      copies = [copy]
      if name == :clone
        if singleton
          %i[initialize_copy initialize_clone].each do |hook|
            copies.concat(clone_hook_results(singleton[hook], copies, singleton))
            copies.uniq!(&:object_id)
          end
        end
        copies.each do |result|
          @literal_overrides[result] = singleton.dup if singleton
          @frozen_facts[result] = true if @frozen_facts.key?(receiver)
        end
      end
      return overridden ? nil : copy if copies.one? && !values&.any?

      join_facts([*copies, *values])
    end

    # shortcut: replay top-level super and literal writes until hook bodies can be interpreted directly.
    def clone_hook_results(bodies, super_results, singleton)
      Array(bodies).flat_map do |body|
        results = nil
        body.body.each do |statement|
          consume_step!
          returned = statement.is_a?(Prism::ReturnNode)
          effect = returned ? statement.arguments&.arguments&.first : statement
          if effect.is_a?(Prism::ForwardingSuperNode) && !effect.block
            results = super_results
          elsif effect.is_a?(Prism::CallNode) && (!effect.receiver || effect.receiver.is_a?(Prism::SelfNode)) &&
                %i[replace []=].include?(effect.name) && !effect.block && !singleton.include?(effect.name)
            arguments = Array(effect.arguments&.arguments)
            arity = effect.name == :replace ? 1 : 2
            if arguments.size == arity && arguments.all? { |argument| literal_result?(argument) }
              arguments.each { |argument| evaluate(argument) }
              results ||= Array(write_clone(super_results.first, :clear, []))
              results = results.filter_map do |result|
                consume_step!
                write_clone(result, effect.name, arguments)
              end
            end
          end
          break if returned
        end
        results || Array(write_clone(super_results.first, :clear, []))
      end.uniq(&:object_id)
    end

    def write_clone(source, name, arguments)
      pending = {}.compare_by_identity
      result = update_container_source(source, name, arguments, pending)
      return unless result

      literal, elements, original = pending.fetch(result)
      link_container_versions(result, literal, elements, {}, original)
    end

    def update_literal_container(receiver, node, arguments)
      return if node.block

      pending = {}.compare_by_identity
      sources = @joined_facts[receiver]
      if !sources && (choices = @receiver_choices&.[](receiver))
        containers, others = choices.partition(&:readable_container?)
        return if containers.empty?

        sources = containers.flat_map { |fact| container_sources(fact) }.uniq(&:object_id)
      end
      if sources
        outcomes = sources.map do |source|
          consume_step!
          update_container_source(source, node.name, arguments, pending)
        end
        return if outcomes.any?(&:nil?)

        updated = others ? uncertain_join(:container_write, others + outcomes) : join_facts(outcomes)
      else
        updated = update_container_source(receiver, node.name, arguments, pending)
        return unless updated
      end

      written = updated
      if (overrides = @literal_overrides&.[](receiver))
        updated = join_facts([receiver, written]) if overrides.include?(node.name) || overrides.include?(ANY_HASH_WRITER)
        @literal_overrides[updated] = overrides
      end
      replacements = updated_container_aliases(receiver, updated, sources, outcomes, pending)
      pending.each do |fact, (literal, elements, source)|
        link_container_versions(fact, literal, elements, replacements, source)
      end
      count_local_visits
      @locals.each do |name, value|
        next unless replacements.key?(value)

        replacement = replacements.fetch(value)
        record_captured_assignment(name, capture_depth(name), replacement) if @capture_changes || @generated_definition_depth || @rescue_scope
        @locals[name] = replacement
      end
      updated
    end

    def updated_container_aliases(receiver, updated, sources, outcomes, pending)
      replacements = {}.compare_by_identity
      replacements[receiver] = updated
      return replacements unless sources || @fact_dependents.key?(receiver)

      dependents = collect_container_dependents([receiver, *sources], updated)
      sources&.zip(outcomes)&.each do |source, outcome|
        @literal_overrides[outcome] = @literal_overrides[source] if @literal_overrides&.key?(source)
        replacements[source] = join_facts([source, outcome])
      end
      literals, joins = dependents.reject { |fact| replacements.key?(fact) || !current_fact(fact).equal?(fact) }
                                  .partition { |fact| !@joined_facts.key?(fact) }
      literals.each do |fact|
        replacement = stage_container_write(@literal_containers[fact], pending)
        record_container_replacement(fact, replacement, replacements) if replacement
      end
      joins.each do |fact|
        replacement = join_facts(@joined_facts.fetch(fact).map { |source| replacements.fetch(source, source) })
        record_container_replacement(fact, replacement, replacements)
      end
      replacements
    end

    def record_container_replacement(fact, replacement, replacements)
      @frozen_facts[replacement] = true if @frozen_facts.key?(fact)
      overrides = @literal_overrides&.[](fact)
      @literal_overrides[replacement] = overrides if overrides
      replacements[fact] = replacement
    end

    def collect_container_dependents(pending, updated)
      seen = {}.compare_by_identity
      seen[updated] = true
      dependents = []
      until pending.empty?
        fact = pending.pop
        next if seen.key?(fact)

        consume_step!
        seen[fact] = true
        dependents << fact
        pending.concat(@fact_dependents[fact]) if @fact_dependents.key?(fact)
      end
      dependents
    end

    def stage_container_write(literal, pending, source: nil, elements: nil)
      literal = literal_pairs(literal) if literal.is_a?(Prism::HashNode)
      return unless literal

      array = literal.is_a?(Prism::ArrayNode)
      elements ||= array ? literal.elements : literal.values
      return unless elements.all? { |element| @value_facts.key?(element) }

      fact = ValueFact.new(kind: :container, exact: false, origin: :container_write, summary: { 'type' => array ? 'array' : 'hash' })
      pending[fact] = [literal, elements, source]
      fact
    end

    def link_container_versions(fact, literal, elements, replacements, source)
      if fact.summary['type'] == 'array'
        elements = elements.map { |node| copy_element_with_replacement(node, replacements, source, fact) }
        entries = elements.each_with_index.to_h { |node, index| [index.to_s, @value_facts.fetch(node)] }
        literal = literal.copy(elements: elements)
        members = entries.values
      else
        literal = literal.transform_values { |node| copy_element_with_replacement(node, replacements, source, fact) }
        entries = { 'symbol' => {}, 'string' => {} }
        literal.each { |(kind, key), node| entries.fetch(kind)[key] = @value_facts.fetch(node) }
        members = entries.values.flat_map(&:values)
      end
      members.reject! { |member| member.equal?(fact) }
      track_container(fact, literal, entries, members)
    end

    def copy_element_with_replacement(node, replacements, source, written)
      fact = @value_facts.fetch(node)
      replacement = fact.equal?(source) ? written : replacements.fetch(fact, fact)
      return node if replacement.equal?(fact)

      read = node.copy
      @value_facts[read] = replacement
      read
    end

    def update_container_source(source, name, arguments, pending)
      literal = @literal_containers[source]
      return unless literal && !@frozen_facts.key?(source)

      if literal.is_a?(Prism::ArrayNode)
        elements = edited_array(literal.elements.dup, name, arguments)
        return unless elements && elements.size <= MAX_ATOMS
        return if elements.any? { |item| item.is_a?(Prism::SplatNode) || item.is_a?(Prism::KeywordHashNode) }

        stage_container_write(literal, pending, source: source, elements: elements)
      else
        stage_container_write(edited_hash(literal, name, arguments), pending, source: source)
      end
    end

    def literal_pairs(node)
      return unless node.is_a?(Prism::HashNode) || node.is_a?(Prism::KeywordHashNode)
      return if node.elements.size > MAX_ATOMS

      node.elements.each_with_object({}) do |pair, entries|
        break unless pair.is_a?(Prism::AssocNode) && (key = literal_key(pair.key))

        entries[key] = pair.value
      end
    end

    def edited_hash(literal, name, arguments)
      pairs = literal.is_a?(Hash) ? literal.dup : literal_pairs(literal)
      return unless pairs

      case name
      when :[]=, :store
        return unless arguments.size == 2 && (key = literal_key(arguments.first))

        pairs[key] = arguments.last
      when :delete
        return unless (key = literal_key(arguments.first))

        pairs.delete(key)
      when :clear then pairs.clear
      when :replace, :merge!, :update
        pairs.clear if name == :replace
        arguments.each do |argument|
          addition = literal_pairs(argument)
          return nil unless addition

          pairs.merge!(addition)
        end
      else return
      end
      return if pairs.size > MAX_ATOMS

      pairs
    end

    def edited_array(elements, name, arguments)
      key = rest_key(arguments.first)
      case name
      when :[]=
        return unless arguments.size == 2 && key.is_a?(Integer) && key.between?(-elements.size, elements.size)

        elements[key] = arguments.last
      when :insert
        return unless key.is_a?(Integer) && key.between?(-elements.size - 1, elements.size)

        elements.insert(key, *arguments.drop(1))
      when :delete_at
        return unless key.is_a?(Integer) && key.between?(-elements.size, elements.size - 1)

        elements.delete_at(key)
      when :push, :append, :<< then elements.concat(arguments)
      when :unshift, :prepend then elements.unshift(*arguments)
      when :pop, :shift
        count = arguments.empty? ? 1 : key
        return unless count.is_a?(Integer) && count >= 0

        elements.public_send(name, [count, elements.size].min)
      when :clear then elements.clear
      when :reverse! then elements.reverse!
      when :rotate!
        count = arguments.empty? ? 1 : key
        return unless count.is_a?(Integer)

        elements.rotate!(count % elements.size) unless elements.empty?
      when :replace, :concat
        return unless arguments.one? && arguments.first.is_a?(Prism::ArrayNode) && arguments.first.elements.size <= MAX_ATOMS

        elements.public_send(name, arguments.first.elements)
      else return
      end
      elements
    end
  end
end
