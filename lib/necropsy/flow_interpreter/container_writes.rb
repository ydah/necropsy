# frozen_string_literal: true

module Necropsy
  class FlowInterpreter
    private

    def record_container_override(receiver, name)
      return unless @literal_containers&.key?(receiver)

      @container_overrides ||= {}.compare_by_identity
      (@container_overrides[receiver] ||= Set.new) << name
    end

    def copy_literal_container(receiver, name)
      return unless @container_copy_overrides && (literal = @literal_containers&.[](receiver)) && receiver.readable_container?

      type = receiver.summary.fetch('type')
      singleton = @container_overrides&.[](receiver)
      overrides = @container_copy_overrides[type]
      selectors = [name, CONTAINER_COPY_HOOKS.fetch(name), :initialize_copy]
      if overrides&.intersect?(selectors) || singleton&.include?(nil) || singleton&.include?(name) ||
         (name == :clone && singleton&.intersect?(selectors))
        invalidate_yielded_facts([receiver])
        return
      end

      # A clone can inherit a singleton reader with behavior beyond the tracked entries.
      return if name == :clone && singleton

      entries = @container_entries.fetch(receiver)
      members = type == 'hash' ? entries.values.flat_map(&:values) : entries.values
      copy = track_container(receiver.dup, literal, entries, members)
      @frozen_facts[copy] = true if name == :clone && @frozen_facts.key?(receiver)
      copy
    end

    def update_literal_container(receiver, node, arguments)
      return if node.block

      if (sources = @joined_facts[receiver])
        outcomes = sources.map do |source|
          consume_step!
          update_container_source(source, node.name, arguments)
        end
        return if outcomes.any?(&:nil?)

        updated = join_facts(outcomes)
      else
        updated = update_container_source(receiver, node.name, arguments)
        return unless updated
      end

      @fact_dependents[receiver]&.each { |dependent| invalidate_mutable_fact(dependent) }
      if (overrides = @container_overrides&.[](receiver))
        updated = join_facts([receiver, updated]) if overrides.include?(node.name)
        @container_overrides[updated] = overrides
      end
      if @capture_changes || @generated_definition_depth
        @locals.each do |name, value|
          record_captured_assignment(name, capture_depth(name), updated) if value.equal?(receiver)
        end
      end
      @locals.transform_values! { |value| value.equal?(receiver) ? updated : value }
      updated
    end

    def update_container_source(source, name, arguments)
      literal = @literal_containers[source]
      return unless literal && !@frozen_facts.key?(source)

      literal.is_a?(Prism::ArrayNode) ? update_array(literal, name, arguments) : update_hash(literal, name, arguments)
    end

    def update_array(literal, name, arguments)
      elements = edited_array(literal.elements.dup, name, arguments)
      return unless elements && elements.size <= MAX_ATOMS
      return if elements.any? { |item| item.is_a?(Prism::SplatNode) || item.is_a?(Prism::KeywordHashNode) }

      members = @value_facts.values_at(*elements)
      return if members.any?(&:nil?)

      updated = ValueFact.new(kind: :container, exact: false, origin: :container_write, summary: { 'type' => 'array' })
      entries = members.each_with_index.to_h { |member, index| [index.to_s, member] }
      track_container(updated, literal.copy(elements: elements), entries, members)
    end

    def literal_pairs(node)
      return unless node.is_a?(Prism::HashNode) || node.is_a?(Prism::KeywordHashNode)
      return if node.elements.size > MAX_ATOMS

      node.elements.each_with_object({}) do |pair, entries|
        break unless pair.is_a?(Prism::AssocNode) && (key = literal_key(pair.key))

        entries[key] = pair.value
      end
    end

    def update_hash(literal, name, arguments)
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

      entries = { 'symbol' => {}, 'string' => {} }
      pairs.each do |(kind, key), value|
        return nil unless @value_facts.key?(value)

        entries[kind][key] = @value_facts[value]
      end
      updated = ValueFact.new(kind: :container, exact: false, origin: :container_write, summary: { 'type' => 'hash' })
      track_container(updated, pairs, entries, entries.values.flat_map(&:values))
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
