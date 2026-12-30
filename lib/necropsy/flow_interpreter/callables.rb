# frozen_string_literal: true

module Necropsy
  class FlowInterpreter
    CallableOverride = Data.define(:target, :possible, :body)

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
      (@callable_returns ||= {}.compare_by_identity)[callable] = value if !value.exact || value.kind == :callable_set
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

    def record_callable_override(receiver, name, declaration, possible:)
      tables = (@callable_overrides ||= {}.compare_by_identity)
      possible ||= @possible_override
      expression = callable_override_expression(declaration&.body)
      body = [expression, declaration, @block_scopes&.last&.first] if expression
      entry = CallableOverride.new(receiver, possible, body)
      @joined_facts.fetch(receiver) { [receiver] }.each do |source|
        overrides = (tables[source] ||= {})
        previous = overrides.fetch(name, [])
        # A joined receiver selects one source, so other aliases may still see older methods.
        unless possible
          previous = if source.equal?(receiver)
                       []
                     else
                       previous.reject { |override| override.target.equal?(receiver) }
                     end
        end
        overrides[name] = [entry, *previous]
      end
      true
    end

    def effective_callable_overrides(receiver, name, joined)
      entries = @callable_overrides&.dig(receiver, name)
      return unless entries

      active = []
      entries.each do |entry|
        consume_step!
        definite = !entry.possible && (entry.target.equal?(receiver) || entry.target.equal?(joined))
        active << [entry.body, definite]
        break if definite
      end
      active
    end

    def literal_callable?(fact)
      fact&.kind == :callable_set && (fact.origin == 'literal_callable' || @joined_facts.key?(fact))
    end

    def invoke_joined_callable(node, joined, choices, arguments)
      locals = @locals
      invalidations = @invalidated_facts
      possible_override = @possible_override
      return joined if node.name == :itself && choices.none? { |receiver| @callable_overrides&.dig(receiver, :itself) }

      combined_invalidations = invalidations.dup
      @possible_override = true
      branches = choices.map do |receiver|
        consume_step!
        count_local_visits(locals)
        @locals = locals.dup
        @invalidated_facts = invalidations.dup
        value = invoke_callable(node, receiver, arguments, joined: joined)
        combined_invalidations.merge!(@invalidated_facts)
        [value, @locals, transfer?(value) ? value.kind : nil]
      end
      @locals = locals
      @invalidated_facts = combined_invalidations
      result = join_branch_results(branches)
      return uncertain_join(:call_result, [result]) if result.exact_instance_types?
      return result.with(origin: :possible_collection_input) if result.exact_class_object?

      result
    ensure
      unless branches
        @locals = locals
        @invalidated_facts = invalidations
      end
      @possible_override = possible_override
    end

    def invoke_callable(node, receiver, arguments, joined: nil)
      overrides = effective_callable_overrides(receiver, node.name, joined)
      if overrides
        values = overrides.filter_map { |body, _| callable_override_result(node, body, arguments) if body }
        _, definite = overrides.last
        if definite && values.size == overrides.size
          return values.one? ? values.first : join_callable_results(values)
        end
      end

      stored = @stored_lambdas&.[](receiver)
      original = if COPY_OR_IDENTITY.include?(node.name)
                   node.name == :itself ? receiver : copy_literal_callable(receiver, node.name, joined)
                 elsif stored && @block_scopes.none? { |scope, _| scope.equal?(stored.first) }
                   stored_lambda_result(*stored, arguments, receiver, !overrides.nil?)
                 else
                   callable_result(receiver)
                 end
      overrides ? join_callable_results([original, *values]) : original
    end

    def join_callable_results(values)
      return join_facts(values) if values.all? { |fact| literal_callable?(fact) }

      if values.all?(&:exact_class_object?)
        result = join_facts(values)
        return result.with(origin: :possible_collection_input) if result.exact_class_object?
      end

      uncertain_join(:call_result, values)
    end

    # shortcut: skip only simple discarded statements until override bodies can be replayed in their defining scope.
    def callable_override_expression(body)
      return unless body.is_a?(Prism::StatementsNode)

      body.body.each do |expression|
        consume_step!
        if expression.is_a?(Prism::ReturnNode)
          arguments = expression.arguments&.arguments
          return unwrap_callable_parentheses(arguments.first) if arguments&.one?

          break
        end
        return unwrap_callable_parentheses(expression) if expression.equal?(body.body.last)
        break unless callable_constant_call?(expression) || literal_result?(expression)
      end
      nil
    end

    def callable_override_result(invocation, override, arguments)
      expression, declaration, scope = override
      return evaluate(expression) if expression.is_a?(Prism::LambdaNode)
      return callable_override_value(invocation, expression) unless expression.is_a?(Prism::LocalVariableReadNode)

      captures = !declaration.is_a?(Prism::DefNode) && scope.equal?(@block_scopes&.last&.first)
      count_local_visits if captures
      locals = captures ? @locals.except(*declaration.locals) : {}
      each_lambda_argument(declaration, arguments) do |name, value, parameter|
        consume_step!
        if !value && parameter.respond_to?(:value)
          default = unwrap_callable_parentheses(parameter.value)
          value = callable_override_value(invocation, default, locals)
          return nil unless value
        end
        locals[name] = value if value
      end
      current_fact(locals[expression.name])
    end

    def callable_override_value(invocation, expression, locals = nil)
      return current_fact(locals&.[](expression.name)) if expression.is_a?(Prism::LocalVariableReadNode)

      callable_return_call(invocation, expression) || (evaluate(expression) if literal_result?(expression))
    end

    def callable_constant_call?(expression)
      expression.is_a?(Prism::CallNode) && !expression.arguments&.arguments&.any? && !expression.block &&
        !expression.safe_navigation? && constant_name(expression.receiver)
    end

    def callable_return_call(invocation, expression)
      return unless callable_constant_call?(expression)

      calls = (@callable_return_calls ||= {}.compare_by_identity)
      results = (calls[invocation] ||= {}.compare_by_identity)
      results[expression] ||= ValueFact.unknown(:call_result)
    end

    def copy_literal_callable(receiver, name, joined)
      copy = receiver.dup
      stored = @stored_lambdas&.[](receiver)
      result = @callable_returns&.[](receiver)
      @stored_lambdas[copy] = stored if stored
      @callable_returns[copy] = result if result
      if name == :clone && (overrides = @callable_overrides&.[](receiver))
        @callable_overrides[copy] = overrides.to_h do |selector, _|
          snapshot = effective_callable_overrides(receiver, selector, joined).map do |body, definite|
            CallableOverride.new(copy, !definite, body)
          end
          [selector, snapshot]
        end
      end
      copy
    end

    def invokes_stored_lambda?(node, depth)
      return false unless (@stored_lambdas || @callable_overrides) && node.is_a?(Prism::CallNode) && LAMBDA_CALLS.include?(node.name) && !node.block

      receiver = node.receiver
      return false unless receiver.is_a?(Prism::LocalVariableReadNode) && receiver.depth >= depth

      fact = @locals[receiver.name]
      return false unless literal_callable?(fact)

      @joined_facts.fetch(fact) { [fact] }.any? do |choice|
        @stored_lambdas&.key?(choice) || @callable_overrides&.dig(choice, node.name)
      end
    end

    def invoked_lambda(node)
      return unless node.is_a?(Prism::CallNode) && LAMBDA_CALLS.include?(node.name)

      receiver = unwrap_callable_parentheses(node.receiver)
      return receiver if receiver.is_a?(Prism::LambdaNode)
      return unless receiver.is_a?(Prism::CallNode) && native_lambda?(receiver)

      receiver.block if receiver.block.is_a?(Prism::BlockNode)
    end

    def unwrap_callable_parentheses(expression)
      while expression.is_a?(Prism::ParenthesesNode)
        consume_step!
        body = expression.body
        return unless body.is_a?(Prism::StatementsNode) && body.body.one?

        expression = body.body.first
      end
      expression
    end

    def native_lambda?(node)
      @native_lambda && node.name == :lambda && !node.receiver && !node.arguments
    end

    def block_local_names(node)
      node.parameters&.type == :it_parameters_node ? node.locals + [IT_PARAMETER] : node.locals
    end

    def lambda_locals(node, arguments)
      count_local_visits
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
      when :block_parameters_node, :parameters_node
        parameters = node.parameters
        parameters = parameters.parameters if parameters.is_a?(Prism::BlockParametersNode)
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
