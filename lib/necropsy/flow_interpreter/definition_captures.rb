# frozen_string_literal: true

module Necropsy
  class FlowInterpreter
    private

    def generated_method_call?(node, arguments)
      selector = node.name
      selector = literal_key(arguments.first)&.last&.to_sym if SEND_CALLS.include?(selector)
      %i[define_method define_singleton_method].include?(selector)
    end

    def capture_binding(name, depth)
      [@block_scopes&.[](-1 - depth)&.first, name]
    end

    def record_definition_capture(node, depth, fact, declarations)
      binding = capture_binding(node.name, node.depth - depth)
      fact ||= read_local(node, depth: depth + (@block_scopes&.length || 0)) if binding.first.nil?
      # Generated methods close over bindings, so later writes also contribute possible values.
      values = declarations[binding] ||= begin
        captured = [fact, *@generated_capture_writes&.[](binding)].compact
        ((@capture_changes ||= {})[binding] ||= []) << captured
        captured
      end
      (@definition_capture_reads ||= {}.compare_by_identity)[node] = values
    end

    def record_captured_assignment(name, depth, value)
      return unless @capture_changes || @generated_definition_depth || @rescue_scope

      binding = capture_binding(name, depth)
      (@rescue_scope.writes[binding] ||= []) << value if @rescue_scope
      if @generated_definition_depth && @block_scopes.length - depth < @generated_definition_depth
        ((@generated_capture_writes ||= {})[binding] ||= []) << value
      end
      @capture_changes&.[](binding)&.each { |values| values << value }
    end

    def evaluate_generated_block(block)
      previous_depth = @generated_definition_depth
      previous_constants = @constant_facts
      previous_overrides = @literal_overrides
      # The declaration records possible writes without applying the body to the enclosing flow.
      @generated_definition_depth = (@block_scopes&.length || 0) + 1
      @constant_facts = previous_constants.dup
      @literal_overrides = previous_overrides&.transform_values(&:dup)
      evaluate_callable(block, locals: @locals.except(*block_local_names(block)))
    ensure
      @generated_definition_depth = previous_depth
      @constant_facts = previous_constants
      @literal_overrides = previous_overrides
    end

    def definition_capture_fact(inputs)
      values = inputs.compact.flat_map { |fact| @receiver_choices&.[](fact) || [fact] }
      values.uniq!(&:object_id)
      values.reject! do |fact|
        fact.origin == 'rest_element' || (fact.origin == 'unbound_local' && !fact.summary['parameter_owner'])
      end
      return ValueFact.unknown(:captured_local) if values.empty?

      value = uncertain_join(:definition_capture, values.map do |fact|
        if fact.exact_instance_types? || fact.exact_class_object?
          fact.with(origin: 'possible_collection_input')
        else
          fact
        end
      end)
      (@receiver_choices ||= {}.compare_by_identity)[value] = values
      value
    end

    def alternative_call_result(node, receiver, arguments)
      return unless @receiver_choices

      receivers = @receiver_choices[receiver]
      captured = receiver&.origin == 'definition_capture'
      if node.name == :new && receivers && captured
        return definition_capture_fact(receivers.filter_map do |fact|
          ValueFact.instance_types(fact.values) if fact.exact_class_object?
        end)
      end

      if ARRAY_READERS.include?(node.name) && arguments.empty? && receivers
        values = receivers.flat_map do |fact|
          consume_step!
          fact.readable_container? && fact.summary['type'] == 'array' ? array_endpoint_values(node.name, fact) : []
        end
        return captured ? definition_capture_fact(values) : uncertain_join(:call_result, values)
      end

      return unless CONTAINER_READERS.include?(node.name) && arguments.one?

      key = current_fact(@value_facts[arguments.first])
      keys = @receiver_choices[key]
      return unless receivers || keys

      captured ||= key&.origin == 'definition_capture'
      values = (receivers || [receiver]).compact.flat_map do |fact|
        (keys || [key]).map do |index|
          consume_step!
          container_lookup(fact, arguments, key_fact: index, captured: captured)
        end
      end
      captured ? definition_capture_fact(values) : uncertain_join(:call_result, values)
    end

    def capture_depth(name)
      return 0 unless @block_scopes

      scope = @block_scopes.rindex { |block, _| block.locals.include?(name) } || -1
      @block_scopes.length - scope - 1
    end

    def definition_captures
      return unless @definition_capture_reads

      DefinitionCaptures.new(@definition_capture_reads.freeze, @container_entries.freeze, @joined_facts.freeze)
    end

    def container_entries_for(fact)
      @container_entries[fact] || @definition_capture_input&.container_entries&.[](fact)
    end

    def container_sources(fact)
      @joined_facts[fact] || @definition_capture_input&.joined_facts&.[](fact) || [fact]
    end
  end
end
