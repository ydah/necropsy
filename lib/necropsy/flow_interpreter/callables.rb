# frozen_string_literal: true

module Necropsy
  class FlowInterpreter
    private

    def evaluate_callable(node, locals: nil)
      (@block_scopes ||= []) << [node, @locals]
      previous_returns = @return_facts
      previous_invalidations = @invalidated_facts
      previous_mutable_constants = @external_mutable_facts
      @invalidated_facts = previous_invalidations.dup
      @return_facts = []
      if (arguments = @lambda_arguments&.delete(node))
        locals = @locals.except(*node.locals)
        each_lambda_argument(node, arguments) do |name, value, parameter|
          value, = evaluate_branch(parameter.value, locals) if !value && parameter.respond_to?(:value)
          locals[name] ||= value if value && !transfer?(value)
        end
      elsif @on_uncertain_join && node.is_a?(Prism::LambdaNode) && node.parameters
        names = node.parameters.type == :it_parameters_node ? [:it] : node.locals
        slots = names.to_h { |name| [name, ValueFact.unknown(:lambda_parameter)] }
        locals = @locals.merge(slots)
      end
      locals ||= node.locals.empty? ? @locals : @locals.except(*node.locals)
      value, = evaluate_branch(node.body, locals)
      value = return_fact(value)
      callable = ValueFact.new(kind: :callable_set, values: ['block'], exact: true, origin: :literal_callable,
                               summary: { 'return_fact' => value.to_h })
      (@stored_lambdas ||= {}.compare_by_identity)[callable] = [node, slots] if slots
      (@callable_returns ||= {}.compare_by_identity)[callable] = value unless value.exact
      callable
    ensure
      @block_scopes.pop
      @return_facts = previous_returns
      @invalidated_facts = previous_invalidations
      @external_mutable_facts = previous_mutable_constants
    end

    def callable_result(receiver_fact)
      return ValueFact.unknown(:not_callable) unless receiver_fact.kind == :callable_set

      return @callable_returns[receiver_fact] if @callable_returns&.key?(receiver_fact)

      return_fact = receiver_fact.summary&.fetch('return_fact', nil)
      return_fact.is_a?(Hash) ? ValueFact.from_h(return_fact) : ValueFact.unknown(:unknown_callable_return)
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

    def stored_lambda_result(node, slots, arguments, result)
      each_lambda_argument(node, arguments) do |name, value|
        next unless value

        slot = slots.fetch(name)
        @on_uncertain_join.call(slot, [value]) unless slot.equal?(value)
        result = value if slot.equal?(result)
      end
      result
    end

    def each_lambda_argument(node, arguments)
      arguments = expand_rest_literals(arguments) if arguments.any?(Prism::SplatNode)
      return if arguments.any?(Prism::SplatNode)

      case node.parameters&.type
      when :it_parameters_node
        yield :it, @value_facts[arguments.first] if arguments.one?
      when :numbered_parameters_node
        node.parameters.maximum.times do |index|
          yield :"_#{index + 1}", @value_facts[arguments[index]] if arguments[index]
        end
      when :block_parameters_node
        parameters = node.parameters.parameters
        return unless parameters

        keywords = {}
        if parameters.keywords.any? && arguments.last.is_a?(Prism::KeywordHashNode)
          keywords = lambda_keywords(arguments.last)
          arguments = arguments[0...-1]
        end
        values = @value_facts.values_at(*arguments)
        posts = values.pop(parameters.posts.size)
        positionals = parameters.requireds + parameters.optionals
        positionals.zip(values).concat(parameters.posts.zip(posts)).each do |parameter, value|
          yield parameter.name, value, parameter if parameter.respond_to?(:name)
        end
        return unless keywords

        parameters.keywords.each { |parameter| yield parameter.name, keywords[parameter.name.to_s], parameter }
      end
    end

    def lambda_keywords(node)
      node.elements.each_with_object({}) do |pair, values|
        if pair.is_a?(Prism::AssocSplatNode)
          hash = current_fact(@value_facts[pair.value])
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
