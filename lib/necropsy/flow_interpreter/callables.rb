# frozen_string_literal: true

module Necropsy
  class FlowInterpreter
    private

    def evaluate_callable(node, locals: nil, updates: nil, local_returns: true, stored: node.is_a?(Prism::LambdaNode))
      (@block_scopes ||= []) << [node, @locals]
      previous_returns = @return_facts
      previous_reads = @reads_capture
      @reads_capture = false
      previous_invalidations = @invalidated_facts
      previous_scope = @rescue_scope
      previous_mutable_constants = @external_mutable_facts
      @invalidated_facts = previous_invalidations.dup
      @return_facts = [] if local_returns
      names = block_local_names(node)
      invocation = @lambda_arguments&.delete(node)
      deferred = (stored && !invocation) || @generated_definition_depth
      previous_overrides = @callable_overrides
      @callable_overrides = previous_overrides&.transform_values(&:dup) if deferred
      if invocation
        arguments, updates = invocation
        locals = lambda_locals(node, arguments)
      elsif stored
        @rescue_scope = nil
        if @on_uncertain_join
          slots = names.to_h { |name| [name, ValueFact.unknown(:lambda_parameter)] }
          locals = locals ? @locals.merge(locals, slots) : @locals.merge(slots)
        end
      elsif @generated_definition_depth
        @rescue_scope = nil
      end
      locals ||= names.empty? ? @locals : @locals.except(*names)
      value, after = evaluate_branch(node.body, locals)
      if updates
        locals.each do |name, before|
          next if before.equal?(after[name]) || !before&.readable_container?

          updates[before] = after[name] if after[name]&.origin == 'container_write'
        end
      end
      return unless local_returns

      value = return_fact(value)
      callable = ValueFact.new(kind: :callable_set, values: ['block'], exact: true, origin: :literal_callable,
                               summary: { 'return_fact' => value.to_h })
      if slots
        dynamic = @reads_capture || locals.any? { |name, before| !slots.key?(name) && !before.equal?(after[name]) }
        (@stored_lambdas ||= {}.compare_by_identity)[callable] = [node, slots, dynamic] if node.parameters || dynamic
      end
      (@callable_returns ||= {}.compare_by_identity)[callable] = value unless value.exact
      callable
    ensure
      @block_scopes.pop
      @return_facts = previous_returns
      @invalidated_facts = previous_invalidations
      @reads_capture ||= previous_reads
      @rescue_scope = previous_scope
      @callable_overrides = previous_overrides if deferred
      @external_mutable_facts = previous_mutable_constants
    end

    def callable_result(receiver_fact)
      return @callable_returns[receiver_fact] if @callable_returns&.key?(receiver_fact)

      return_fact = receiver_fact.summary&.fetch('return_fact', nil)
      return_fact.is_a?(Hash) ? ValueFact.from_h(return_fact) : ValueFact.unknown(:call_result)
    end

    def record_callable_override(receiver, name, body, possible:)
      tables = (@callable_overrides ||= {}.compare_by_identity)
      overrides = (tables[receiver] ||= {})
      # A missing expression retains the native result as a possibility.
      values = possible || @possible_override ? overrides.fetch(name, [nil]) : []
      expression = override_expression(name, body) if body.is_a?(Prism::StatementsNode) && body.body.one?
      overrides[name] = values | [expression]
      true
    end

    def invoke_callable(node, receiver, arguments)
      expressions = @callable_overrides&.dig(receiver, node.name)
      if expressions
        values = expressions.filter_map do |expression|
          next unless expression

          next evaluate(expression) if expression.is_a?(Prism::LambdaNode)

          delegated = callable_return_call(node, expression)
          delegated || (evaluate(expression) if literal_result?(expression))
        end
        if values.size == expressions.size
          return values.one? ? values.first : uncertain_join(:call_result, values)
        end
      end

      stored = @stored_lambdas&.[](receiver)
      original = if COPY_OR_IDENTITY.include?(node.name)
                   node.name == :itself ? receiver : copy_literal_callable(receiver, node.name)
                 elsif stored && @block_scopes.none? { |scope, _| scope.equal?(stored.first) }
                   stored_lambda_result(*stored, arguments, receiver, !expressions.nil?)
                 else
                   callable_result(receiver)
                 end
      expressions ? uncertain_join(:call_result, [original, *values]) : original
    end

    def callable_return_call(invocation, expression)
      return unless expression.is_a?(Prism::CallNode) && !expression.arguments && !expression.block &&
                    !expression.safe_navigation? && constant_name(expression.receiver)

      calls = (@callable_return_calls ||= {}.compare_by_identity)
      results = (calls[invocation] ||= {}.compare_by_identity)
      results[expression] ||= ValueFact.unknown(:call_result)
    end

    def copy_literal_callable(receiver, name)
      copy = receiver.dup
      stored = @stored_lambdas&.[](receiver)
      result = @callable_returns&.[](receiver)
      @stored_lambdas[copy] = stored if stored
      @callable_returns[copy] = result if result
      if name == :clone && (overrides = @callable_overrides&.[](receiver))
        @callable_overrides[copy] = overrides.dup
      end
      copy
    end

    def invokes_stored_lambda?(node, depth)
      return false unless @stored_lambdas && node.is_a?(Prism::CallNode) && LAMBDA_CALLS.include?(node.name) && !node.block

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
      return receiver if receiver.is_a?(Prism::LambdaNode)
      return unless receiver.is_a?(Prism::CallNode) && native_lambda?(receiver)

      receiver.block if receiver.block.is_a?(Prism::BlockNode)
    end

    def native_lambda?(node)
      @native_lambda && node.name == :lambda && !node.receiver && !node.arguments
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

    def stored_lambda_result(node, slots, dynamic, arguments, receiver, overridden)
      previous_returns = @return_facts
      previous_replay = @replaying
      @return_facts = []
      @block_scopes << [node, @locals]
      locals = lambda_locals(node, arguments)
      result = callable_result(receiver)
      slots.each do |name, slot|
        value = locals[name]
        next unless value

        @on_uncertain_join.call(slot, [value]) unless slot.equal?(value)
        result = value if slot.equal?(result)
      end
      if dynamic
        @replaying = true
        @invocation_values ||= {}.compare_by_identity
        @invocation_receivers ||= {}.compare_by_identity
        value, after = evaluate_branch(node.body, slots.merge(locals))
        result = return_fact(value)
        @locals.each do |name, before|
          next if slots.key?(name) || before.equal?(after[name]) || !after.key?(name)

          written = after[name]
          @locals[name] = if !overridden && before.readable_container? && written.origin == 'container_write'
                            written
                          else
                            possible_assignment(:block_write, [before, written])
                          end
        end
      end
      return result unless node.parameters || overridden
      return uncertain_join(:call_result, [result]) if result.exact_instance_types? || result.exact_class_object?

      result
    ensure
      @block_scopes.pop
      @return_facts = previous_returns
      @replaying = previous_replay
    end

    def merge_invocation_facts(table, observations)
      observations.each do |node, values|
        next if values.one?

        merged = table[node] = join_facts(values, unknown: :invocation_result)
        next unless merged.readable_container? && (literal = @literal_containers&.[](values.first))

        @literal_containers[merged] = literal if values.all? { |value| literal.equal?(@literal_containers[value]) }
      end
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
