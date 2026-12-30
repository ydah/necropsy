# frozen_string_literal: true

module Necropsy
  class FlowInterpreter
    private

    def evaluate_callable(node, locals: nil, updates: nil)
      (@block_scopes ||= []) << [node, @locals]
      previous_returns = @return_facts
      previous_invalidations = @invalidated_facts
      previous_writes = @rescue_writes
      previous_mutable_constants = @external_mutable_facts
      @invalidated_facts = previous_invalidations.dup
      @return_facts = []
      names = block_local_names(node)
      if (invocation = @lambda_arguments&.delete(node))
        arguments, updates = invocation
        locals = lambda_locals(node, arguments)
      elsif node.is_a?(Prism::LambdaNode)
        @rescue_writes = nil
        if @on_uncertain_join
          slots = names.to_h { |name| [name, ValueFact.unknown(:lambda_parameter)] }
          locals = @locals.merge(slots)
        end
      elsif @generated_definition_depth
        @rescue_writes = nil
      end
      locals ||= names.empty? ? @locals : @locals.except(*names)
      value, after = evaluate_branch(node.body, locals)
      value = return_fact(value)
      callable = ValueFact.new(kind: :callable_set, values: ['block'], exact: true, origin: :literal_callable,
                               summary: { 'return_fact' => value.to_h })
      if slots || updates
        updates ||= {}.compare_by_identity
        changed = capture_updates(locals, after, updates, slots)
        (@stored_lambdas ||= {}.compare_by_identity)[callable] = [node, slots, !updates.empty?] if slots && (node.parameters || changed)
      end
      (@callable_returns ||= {}.compare_by_identity)[callable] = value unless value.exact
      callable
    ensure
      @block_scopes.pop
      @return_facts = previous_returns
      @invalidated_facts = previous_invalidations
      @rescue_writes = previous_writes
      @external_mutable_facts = previous_mutable_constants
    end

    def capture_updates(locals, after, updates, slots = nil)
      changed = false
      locals.each do |name, before|
        next if before.equal?(after[name]) || slots&.key?(name)

        changed = true
        updates[before] = after[name] if before&.readable_container? && after[name]&.origin == 'container_write'
      end
      changed
    end

    def callable_result(receiver_fact)
      return @callable_returns[receiver_fact] if @callable_returns&.key?(receiver_fact)

      return_fact = receiver_fact.summary&.fetch('return_fact', nil)
      return_fact.is_a?(Hash) ? ValueFact.from_h(return_fact) : ValueFact.unknown(:call_result)
    end

    def invokes_stored_lambda?(node, depth)
      return false unless @stored_lambdas && node.is_a?(Prism::CallNode) && LAMBDA_CALLS.include?(node.name) && !node.arguments && !node.block

      receiver = node.receiver
      receiver.is_a?(Prism::LocalVariableReadNode) && receiver.depth >= depth && @stored_lambdas.key?(@locals[receiver.name])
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

    def block_local_names(node)
      node.parameters&.type == :it_parameters_node ? node.locals + [IT_PARAMETER] : node.locals
    end

    def lambda_locals(node, arguments)
      locals = @locals.except(*block_local_names(node))
      each_lambda_argument(node, arguments) do |name, value, parameter|
        value, locals = evaluate_branch(parameter.value, locals) if !value && parameter.respond_to?(:value)
        locals[name] ||= value if value && !transfer?(value)
      end
      locals
    end

    def stored_lambda_result(node, slots, writes_containers, arguments, receiver)
      previous_returns = @return_facts
      @return_facts = []
      @block_scopes << [node, @locals]
      result = callable_result(receiver)
      overridden = @literal_overrides&.key?(receiver)
      if writes_containers
        inputs = @locals.merge(slots)
        _, after = evaluate_branch(node.body, inputs)
        updates = {}.compare_by_identity
        capture_updates(inputs, after, updates, slots)
        include_unmodified_containers(updates) if overridden
      end
      writes = invalidate_block_effects(node, nil, arguments, updates: updates)
      locals = lambda_locals(node, arguments)
      slots.each do |name, slot|
        value = locals[name]
        next unless value

        @on_uncertain_join.call(slot, [value]) unless slot.equal?(value)
        result = value if slot.equal?(result)
      end
      apply_block_writes(writes, bindings: locals)
      return result unless node.parameters || overridden
      return uncertain_join(:call_result, [result]) if result.exact_instance_types? || result.exact_class_object?

      result
    ensure
      @block_scopes.pop
      @return_facts = previous_returns
    end

    def each_lambda_argument(node, arguments)
      if arguments.any?(Prism::SplatNode)
        arguments = expand_rest_literals(arguments)
        arguments.reject! { |arg| arg.is_a?(Prism::SplatNode) && @value_facts[arg.expression]&.kind == :nil }
        return if arguments.any?(Prism::SplatNode)
      end

      case node.parameters&.type
      when :it_parameters_node
        yield IT_PARAMETER, @value_facts[arguments.first] if arguments.one?
      when :numbered_parameters_node
        node.parameters.maximum.times do |index|
          yield :"_#{index + 1}", @value_facts[arguments[index]] if arguments[index]
        end
      when :block_parameters_node
        parameters = node.parameters.parameters
        return unless parameters

        keywords = {}
        if arguments.last.is_a?(Prism::KeywordHashNode)
          keywords = lambda_keywords(arguments.last)
          if parameters.keywords.any? || parameters.keyword_rest || keywords&.empty?
            arguments = arguments[0...-1]
          elsif !keywords && arguments.last.elements.all?(Prism::AssocSplatNode)
            return
          end
        end
        values = @value_facts.values_at(*arguments)
        posts = values.pop(parameters.posts.size)
        positionals = parameters.requireds + parameters.optionals
        positionals.zip(values).concat(parameters.posts.zip(posts)).each do |parameter, value|
          if parameter.is_a?(Prism::MultiTargetNode) && value&.origin == 'literal_array' && (entries = @container_entries[value])
            parameter.lefts.zip(entries.values) { |part, entry| yield part.name, entry if part.respond_to?(:name) }
          elsif parameter.respond_to?(:name)
            yield parameter.name, value, parameter
          end
        end
        return unless keywords

        parameters.keywords.each { |parameter| yield parameter.name, keywords[parameter.name.to_s], parameter }
      end
    end

    def lambda_keywords(node)
      node.elements.each_with_object({}) do |pair, values|
        if pair.is_a?(Prism::AssocSplatNode)
          hash = current_fact(@value_facts[pair.value])
          next if hash&.kind == :nil
          break unless hash&.exact && (entries = @container_entries.dig(hash, 'symbol'))

          values.merge!(entries)
        elsif pair.key.is_a?(Prism::SymbolNode)
          values[pair.key.unescaped] = @value_facts[pair.value]
        else
          break
        end
      end
    end
  end
end
