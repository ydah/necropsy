# frozen_string_literal: true

module Necropsy
  class FlowInterpreter
    RestWrite = Data.define(:receiver, :name, :arguments, :key)
    private_constant :RestWrite

    private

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
      count_local_visits
      @locals.transform_values! { |value| value.equal?(receiver) ? updated : value }
      updated
    end

    def expand_rest_literals(elements)
      elements.flat_map do |element|
        next element unless element.is_a?(Prism::SplatNode) && element.expression.is_a?(Prism::ArrayNode)

        nested = element.expression.elements
        element.expression.contains_splat? ? expand_rest_literals(nested) : nested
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
  end
end
