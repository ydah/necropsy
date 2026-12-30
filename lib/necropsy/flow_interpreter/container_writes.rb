# frozen_string_literal: true

module Necropsy
  class FlowInterpreter
    private

    def record_literal_override(receiver, name, body = nil)
      return unless @literal_containers&.key?(receiver) || @stored_lambdas&.key?(receiver)

      @literal_overrides ||= {}.compare_by_identity
      overrides = (@literal_overrides[receiver] ||= {})
      values = (overrides[name] ||= [])
      if body.is_a?(Prism::StatementsNode) && (value = body.body.last)
        value = value.arguments&.arguments&.first if value.is_a?(Prism::ReturnNode)
        if %i[initialize_clone initialize_copy].include?(name)
          return true unless value.is_a?(Prism::CallNode) && value.name == :replace && !value.receiver

          value = value.arguments&.arguments&.first
        end
        overrides[name] = values | [value] if value
      end
      true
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
      if overrides&.intersect?(selectors) || singleton&.include?(nil) || singleton&.include?(name) ||
         (name == :clone && (singleton&.include?(:initialize_clone) || singleton&.include?(:initialize_copy)))
        values = literal_override_values(singleton&.[](name))
        values.concat(literal_override_values(singleton[:initialize_clone] || singleton[:initialize_copy])) if name == :clone && singleton
        return if values.empty?
      end

      entries = @container_entries.fetch(receiver)
      members = type == 'hash' ? entries.values.flat_map(&:values) : entries.values
      copy = track_container(receiver.dup, literal, entries, members)
      @literal_overrides[copy] = singleton.dup if name == :clone && singleton
      @frozen_facts[copy] = true if name == :clone && @frozen_facts.key?(receiver)
      values ? join_facts([copy, *values]) : copy
    end

    def update_literal_container(receiver, node, arguments)
      return if node.block

      pending = {}.compare_by_identity
      if (sources = @joined_facts[receiver])
        outcomes = sources.map do |source|
          consume_step!
          update_container_source(source, node.name, arguments, pending)
        end
        return if outcomes.any?(&:nil?)

        updated = join_facts(outcomes)
      else
        updated = update_container_source(receiver, node.name, arguments, pending)
        return unless updated
      end

      written = updated
      if (overrides = @literal_overrides&.[](receiver))
        updated = join_facts([receiver, written]) if overrides.include?(node.name)
        @literal_overrides[updated] = overrides
      end
      replacements = updated_container_aliases(receiver, updated, sources, outcomes, pending)
      pending.each do |fact, (literal, elements, source)|
        register_container_write(fact, literal, elements, replacements, source)
      end
      @locals.each do |name, value|
        next unless replacements.key?(value)

        replacement = replacements.fetch(value)
        record_captured_assignment(name, capture_depth(name), replacement) if @capture_changes || @generated_definition_depth || @rescue_writes
        @locals[name] = replacement
      end
      updated
    end

    def updated_container_aliases(receiver, updated, sources, outcomes, pending)
      replacements = {}.compare_by_identity
      replacements[receiver] = updated
      return replacements unless sources || @fact_dependents.key?(receiver)

      dependents = collect_container_dependents([receiver, *sources], updated)
      sources&.zip(outcomes)&.each { |source, outcome| replacements[source] = join_facts([source, outcome]) }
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

    def register_container_write(fact, literal, elements, replacements, source)
      # Resolve back edges after all versions exist so earlier reads keep their original entries.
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
