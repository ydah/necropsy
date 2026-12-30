# frozen_string_literal: true

module Necropsy
  class AstScanner
    private

    def record_call_arguments(metadata, context, node, offset: 0)
      expanded = record_expanded_arguments(metadata, context, node, offset)
      if (variants = @collection_flow.splat_variants(expanded, context))
        metadata['conversion_arguments'] = variants.map do |values|
          variant = context.dup
          variant.argument_overrides = values
          arguments = { 'possible_arguments' => true }
          record_expanded_arguments(arguments, variant, node, offset)
          arguments
        end
      end
      expanded
    end

    def record_expanded_arguments(metadata, context, node, offset)
      complete = true
      mutable_positionals = false
      values = @collection_flow.expanded_arguments(node, context) do |kind|
        complete = false
        mutable_positionals = true if kind == :positional
      end
      metadata['arguments'] = call_arguments(values, offset: offset, complete: complete)
      record_argument_facts(metadata, context, values) unless values.empty?
      if mutable_positionals
        original = node.arguments.arguments
        fallback = { 'arguments' => call_arguments(original, offset: offset) }
        record_argument_facts(fallback, context, original)
        if fallback['argument_value_facts'] || fallback['forwarded_parameters'] || fallback['argument_result_ids']
          metadata['unexpanded_positional_arguments'] = fallback
        end
      end
      values
    end

    def implicit_super_arguments(node, context)
      parameters = context.method_parameters
      return [{ 'arguments' => call_arguments([]) }] unless parameters.is_a?(Prism::ParametersNode)

      variants = [context.flow_result&.super_locals&.[](node) || {}]
      [parameters.rest, parameters.keyword_rest].each do |rest|
        next unless rest.respond_to?(:name) && rest.name

        value = variants.first[rest.name]
        choices = @collection_flow.alternatives(value)
        next unless choices && choices.size <= FlowInterpreter::MAX_ATOMS

        variants = variants.flat_map { |locals| choices.map { |choice| locals.merge(rest.name => choice) } }
      end
      arguments = variants.map { |locals| super_arguments_for(context, parameters, locals) }.uniq
      arguments.each { |variant| variant['possible_arguments'] = true } if arguments.size > 1
      arguments
    end

    def super_arguments_for(context, parameters, locals)
      metadata = {}
      leading = parameters.requireds + parameters.optionals
      positionals = leading.map.with_index do |parameter, index|
        super_argument_fact(metadata, context, locals, parameter, index)
      end
      forwarding = parameters.keyword_rest.is_a?(Prism::ForwardingParameterNode)
      if parameters.rest.is_a?(Prism::RestParameterNode) || forwarding
        rest = reassigned_super_rest(locals, parameters.rest&.name)
        if rest&.exact && rest.summary&.fetch('type', nil) == 'array' && rest.summary.key?('entries')
          rest.summary.fetch('entries').each_value do |entry|
            positionals << super_rest_entry(metadata, context, positionals.size, entry)
          end
        elsif rest&.kind != :nil
          metadata['uncertain_super_rest'] = true if rest
          metadata['forwarded_rest'] = {
            'indices' => [positionals.size], 'leading' => leading.size, 'trailing' => parameters.posts.size
          }
          record_rest_writes(metadata, metadata.fetch('forwarded_rest'), context, locals[parameters.rest.name]) unless forwarding || rest
          positionals << nil
        end
      end
      parameters.posts.each_with_index do |parameter, index|
        positionals << super_argument_fact(metadata, context, locals, parameter, positionals.size, index - parameters.posts.size)
      end
      metadata['argument_value_facts'] = positionals if positionals.any?
      keywords = implicit_super_keywords(metadata, context, locals, parameters, forwarding)
      metadata['arguments'] = {
        'complete' => !(metadata['forwarded_rest'] || metadata['forwarded_keywords_except'] || metadata['non_symbol_keywords']),
        'positional_count' => positionals.size,
        'keywords' => keywords
      }
      metadata
    end

    def implicit_super_keywords(metadata, context, locals, parameters, forwarding)
      keywords = {}
      signature_keywords = parameters.keywords.map { |parameter| parameter.name.to_s }
      if parameters.keyword_rest.is_a?(Prism::KeywordRestParameterNode) || forwarding
        rest = reassigned_super_rest(locals, parameters.keyword_rest.name) unless forwarding
        if rest&.exact && rest.summary&.fetch('type', nil) == 'hash' && rest.summary.key?('entries')
          rest.summary.fetch('entries').fetch('symbol').each do |name, entry|
            keywords[name] = super_rest_entry(metadata, context, name, entry) unless signature_keywords.include?(name)
          end
          metadata['non_symbol_keywords'] = true if rest.summary.fetch('entries').fetch('string').any?
        elsif rest&.kind != :nil
          metadata['uncertain_super_keywords'] = true if rest
          fact = locals[parameters.keyword_rest.name] unless forwarding || rest
          record_forwarded_keywords(metadata, context, fact, keywords, signature_keywords)
        end
      end

      parameters.keywords.each do |parameter|
        name = parameter.name.to_s
        metadata['keyword_sources']&.push(name)
        keywords[name] = super_argument_fact(metadata, context, locals, parameter, name)
      end
      metadata['keyword_value_facts'] = keywords if keywords.values.any?
      keywords.keys.sort
    end

    def super_argument_fact(metadata, context, locals, parameter, index, position = index)
      name = parameter.name if parameter.respond_to?(:name)
      fact = locals[name]
      fact = nil if fact && name.start_with?('_') && parameter_binding(context.method_parameters, name)&.first != parameter
      if !fact || fact.origin == 'unbound_local'
        binding = fact ? parameter_binding(context.method_parameters, fact.summary.fetch('local').to_sym) : [parameter, position]
        return unless binding

        parameters = (metadata['forwarded_parameters'] ||= {})
        slot = bound_parameter_slot(*binding, context)
        if parameter.is_a?(Prism::OptionalParameterNode) && name.start_with?('_')
          _, first = parameter_binding(context.method_parameters, name)
          if first != position && parameters.key?(first.to_s)
            parameters[first.to_s] = slot.merge('position' => first, 'presence_index' => position)
            slot = slot.slice('position', 'trailing')
          end
        end
        parameters[index.to_s] = slot
        return
      end
      value = argument_value_fact(nil, context, fact)
      unless fact.exact
        @collection_flow.record_argument_result(metadata, index, nil, fact)
        slot = bound_parameter_slot(parameter, position, context).merge('possible' => true)
        slot['fallback'] = true if fact.origin == 'call_result'
        (metadata['forwarded_parameters'] ||= {})[index.to_s] = slot
      end
      value
    end

    def super_rest_entry(metadata, context, index, entry)
      return entry if entry['exact']

      binding = parameter_binding(context.method_parameters, entry.dig('summary', 'local').to_sym) if entry['origin'] == 'unbound_local'
      slot = if entry['origin'] == 'rest_element'
               entry.fetch('summary')
             elsif binding
               bound_parameter_slot(*binding, context)
             else
               { 'position' => index, 'possible' => true }
             end
      (metadata['forwarded_parameters'] ||= {})[index.to_s] = slot
      nil
    end

    def reassigned_super_rest(locals, name)
      fact = locals[name]
      return if fact&.origin == 'unbound_local' && fact.summary.fetch('local') == name.to_s

      fact
    end

    def record_argument_facts(metadata, context, values)
      facts = []
      values.each do |argument|
        case argument
        when Prism::KeywordHashNode
          record_keyword_arguments(metadata, argument, context)
          facts << nil
        when Prism::SplatNode, Prism::ForwardingArgumentsNode
          record_argument_forwarding(metadata, argument, context, facts.size)
          facts << nil
        else
          facts << call_argument_fact(argument, context, metadata, facts.size)
        end
      end
      metadata['argument_value_facts'] = facts if facts.any?
    end

    def record_argument_forwarding(metadata, argument, context, index)
      if argument.is_a?(Prism::SplatNode) && (operand = argument.expression)
        @collection_flow.record_splat_result(metadata, "splat:#{index}", operand, context.argument_fact(operand))
      end
      parameters = context.method_parameters
      return unless parameters.is_a?(Prism::ParametersNode)

      if argument.is_a?(Prism::ForwardingArgumentsNode)
        metadata['forwarded_keywords_except'] = []
      elsif !forwarded_rest?(parameters.rest, argument.expression, context)
        return
      end

      rest = metadata['forwarded_rest'] ||= {
        'indices' => [], 'leading' => parameters.requireds.size + parameters.optionals.size, 'trailing' => parameters.posts.size
      }
      rest.fetch('indices') << index
      record_rest_writes(metadata, rest, context, context.argument_fact(argument.expression)) if argument.is_a?(Prism::SplatNode)
    end

    def forwarded_rest?(rest, operand, context)
      return false unless rest.is_a?(Prism::RestParameterNode) || rest.is_a?(Prism::KeywordRestParameterNode)
      return rest.name.nil? unless operand

      rest.name && parameter_name(operand, context, context.argument_fact(operand)) == rest.name
    end

    def record_rest_writes(metadata, rest, context, fact)
      writes = context.flow_result&.writes_for(fact)
      return unless writes

      positions = {}.compare_by_identity
      changes = writes.each_with_index.map do |write, index|
        positions[write] = index + 1
        args = write.arguments
        case write.name
        when :array
          next { 'repeat' => args.size } if args.all?(Prism::SplatNode)

          index = args.index { |element| element.is_a?(Prism::SplatNode) }
          {
            'prepend' => args.take(index).map { |element| rest_value(metadata, element, context, positions) },
            'append' => args.drop(index + 1).map { |element| rest_value(metadata, element, context, positions) }
          }
        when :[]=
          next unless args.size == 2 && write.key.is_a?(Integer)

          { 'store' => write.key, 'value' => rest_value(metadata, args.last, context, positions) }
        when :clear then { 'replace' => [] }
        when :repeat then { 'repeat' => 2 }
        when :reverse! then { 'reverse' => true }
        when :pop, :shift, :rotate!
          next unless args.empty? || (args.one? && write.key.is_a?(Integer))

          count = write.key || 1
          { write.name.to_s => count } if write.name == :rotate! || count >= 0
        when :delete_at
          { 'delete_at' => write.key } if write.key.is_a?(Integer)
        when :insert
          next unless write.key.is_a?(Integer) && args.size > 1 && args.none?(Prism::SplatNode)

          { 'insert' => write.key, 'values' => args.drop(1).map { |arg| rest_value(metadata, arg, context, positions) } }
        when :concat, :replace
          next unless args.one?

          operation = write.name == :concat ? 'append' : 'replace'
          if args.first.is_a?(Prism::ArrayNode)
            rest_values(metadata, args.first.elements, context, operation, positions)
          elsif (key = returned_argument_key(metadata, args.first, context))
            { 'from_result' => key, 'operation' => operation }
          end
        when :<<, :append, :push, :prepend, :unshift
          operation = %i[prepend unshift].include?(write.name) ? 'prepend' : 'append'
          rest_values(metadata, args, context, operation, positions)
        end
      end
      if changes.include?(nil)
        rest['uncertain'] = true
        changes.map! { |change| change || {} }
      end
      (rest['writes'] ||= {})[rest.fetch('indices').last.to_s] = changes unless changes.empty?
    end

    def rest_values(metadata, args, context, operation, positions)
      return { operation => args.map { |arg| rest_value(metadata, arg, context, positions) } } unless args.any?(Prism::SplatNode)
      return unless args.one? && (key = returned_argument_key(metadata, args.first.expression, context))

      { 'from_result' => key, 'operation' => operation }
    end

    def returned_argument_key(metadata, node, context, keyword: false)
      fact = context.argument_fact(node)
      return unless fact&.origin == 'call_result'

      key = "rest:#{node.location.start_offset}"
      if @collection_flow.escaped_before?(fact, node)
        if keyword
          metadata['uncertain_keyword_writes'] = true
        else
          metadata.fetch('forwarded_rest')['uncertain'] = true
        end
      end
      @collection_flow.record_argument_result(metadata, key, node, fact)
      key
    end

    def rest_value(metadata, node, context, positions)
      fact = context.argument_fact(node)
      if fact&.origin == 'rest_element' && (read = context.flow_result.rest_writes&.[](fact))
        after = positions[context.flow_result.rest_writes[read.receiver]]
        return { 'read' => read.key, 'after' => after, 'default' => fact.summary['default'] }.compact if after
      end
      return { 'argument_result' => returned_argument_key(metadata, node, context) } if fact&.origin == 'call_result'

      parameter_slot(node, context, fact) || argument_value_fact(node, context, fact)
    end

    def record_forwarded_keywords(metadata, context, fact, keywords, excluded)
      entries = {}
      sources = []
      context.flow_result&.writes_for(fact)&.each do |write|
        args = write.arguments
        case write.name
        when :[]=, :store
          unless args.size == 2 && write.key.is_a?(String)
            metadata['uncertain_keyword_writes'] = true
            next
          end

          entries[write.key] = args.last
          sources << write.key if sources.any?
        when :delete
          next unless write.key.is_a?(String)

          entries.delete(write.key)
          sources << write.key if sources.any?
          excluded&.push(write.key)
        when :clear, :update, :merge!, :replace
          if %i[clear replace].include?(write.name)
            excluded = nil
            entries.clear
            sources.clear
          end
          args.each do |arg|
            if arg.is_a?(Prism::HashNode) || arg.is_a?(Prism::KeywordHashNode)
              arg.elements.each do |pair|
                if pair.is_a?(Prism::AssocNode) && pair.key.is_a?(Prism::SymbolNode)
                  entries[pair.key.unescaped] = pair.value
                  sources << pair.key.unescaped if sources.any?
                elsif pair.is_a?(Prism::AssocSplatNode) && (key = returned_argument_key(metadata, pair.value, context, keyword: true))
                  sources << { 'from_result' => key }
                else
                  metadata['uncertain_keyword_writes'] = true
                end
              end
            elsif (key = returned_argument_key(metadata, arg, context, keyword: true))
              sources << { 'from_result' => key }
            else
              metadata['uncertain_keyword_writes'] = true
            end
          end
        else
          metadata['uncertain_keyword_writes'] = true
        end
      end
      if excluded
        metadata['keyword_sources']&.push('incoming_except' => excluded.dup)
        earlier = metadata['forwarded_keywords_except']
        metadata['forwarded_keywords_except'] = earlier ? earlier & excluded : excluded
      end
      entries.each { |name, argument| record_keyword_value(metadata, context, keywords, name, argument) }
      (metadata['keyword_sources'] ||= []).concat(sources) if sources.any?
      add_keyword_names(metadata, entries.keys)
    end

    def add_keyword_names(metadata, names)
      return if names.empty? || !(arguments = metadata['arguments'])

      metadata['arguments'] = arguments.merge('keywords' => (arguments.fetch('keywords') | names).sort)
    end

    def record_keyword_value(metadata, context, keywords, name, argument)
      metadata['keyword_sources']&.push(name)
      metadata['forwarded_keywords_except']&.push(name)
      metadata['forwarded_parameters']&.delete(name)
      metadata['argument_result_ids']&.delete(name)
      keywords[name] = call_argument_fact(argument, context, metadata, name)
    end

    def record_keyword_arguments(metadata, argument, context)
      keywords = {}
      parameters = context.method_parameters
      keyword_rest = parameters.keyword_rest if parameters.is_a?(Prism::ParametersNode)
      argument.elements.each do |pair|
        if pair.is_a?(Prism::AssocSplatNode)
          fact = context.argument_fact(pair.value)
          if forwarded_rest?(keyword_rest, pair.value, context)
            excluded = parameters.keywords.map { |parameter| parameter.name.to_s }
            record_forwarded_keywords(metadata, context, fact, keywords, excluded)
          elsif fact&.origin == 'container_write' && (entries = context.flow_result&.literal_containers&.[](fact)).is_a?(Hash)
            entries.each do |(kind, name), value|
              if kind == 'symbol'
                record_keyword_value(metadata, context, keywords, name, value)
              else
                metadata['non_symbol_keywords'] = true
                record_string_keyword(metadata, context, name, value) if kind == 'string'
              end
            end
            add_keyword_names(metadata, keywords.keys)
            metadata['possible_arguments'] = true
          elsif (key = @collection_flow.record_splat_result(metadata, "keys:#{pair.location.start_offset}", pair.value, fact))
            (metadata['keyword_sources'] ||= []) << { 'from_result' => key }
          elsif fact&.kind != :nil
            metadata['uncertain_keyword_splat'] = true
          end
          next
        end
        next unless pair.is_a?(Prism::AssocNode)

        unless pair.key.is_a?(Prism::SymbolNode)
          metadata['non_symbol_keywords'] = true
          record_string_keyword(metadata, context, pair.key.unescaped, pair.value) if pair.key.is_a?(Prism::StringNode)
          next
        end

        record_keyword_value(metadata, context, keywords, pair.key.unescaped, pair.value)
      end
      keywords.compact!
      metadata['keyword_value_facts'] = keywords unless keywords.empty?
    end

    def record_string_keyword(metadata, context, name, value)
      return unless name.valid_encoding? && (name.ascii_only? || name.encoding == Encoding::UTF_8)

      metadata['keyword_sources']&.push('string_key' => name)
      (metadata['keyword_string_value_facts'] ||= {})[name] = @collection_flow.element_value(value, context, metadata)
    end

    def call_argument_fact(argument, context, metadata, position)
      fact = context.argument_fact(argument) || context.flow_result&.conversion_facts&.[](argument)
      if (slot = parameter_slot(argument, context, fact))
        (metadata['forwarded_parameters'] ||= {})[position.to_s] = slot
        return
      end
      if (sources = parameter_alternatives(argument, context, fact))
        (metadata['forwarded_parameters'] ||= {})[position.to_s] = sources
      end
      value = collection_argument_fact(fact, context, metadata)
      return value if value

      @collection_flow.record_argument_result(metadata, position, argument, fact) unless fact&.exact
      argument_value_fact(argument, context, fact)
    end

    def collection_argument_fact(fact, context, metadata)
      return unless fact&.readable_container? || fact&.origin == 'mixed_join'

      choices = @collection_flow.alternatives(fact) unless context.flow_result&.literal_containers&.key?(fact)
      if choices&.size&.between?(2, FlowInterpreter::MAX_ATOMS) && choices.all? { |choice| choice.readable_container? || choice.kind == :nil }
        values = choices.map { |choice| literal_argument_fact(choice, context, metadata) unless choice.kind == :nil }.uniq
        return values.first if values.size == 1

        summary = { 'collection_choices' => values }
        return fact.to_h.merge('summary' => fact.summary.merge(summary)) if fact.readable_container?

        return ValueFact.new(kind: :container, exact: false, nilable: choices.any?(&:nilable),
                             origin: :possible_collection_input, summary: summary).to_h
      end

      literal_argument_fact(fact, context, metadata) if fact.readable_container?
    end

    def literal_argument_fact(fact, context, metadata)
      return array_argument_fact(fact, context, metadata) if fact.summary['type'] == 'array'

      hash_argument_fact(fact, context, metadata) if fact.exact && fact.summary['type'] == 'hash'
    end

    def array_argument_fact(fact, context, metadata, returned: false)
      entries = fact.summary['entries']
      return fact.to_h if entries&.each_value&.all? { |entry| entry['exact'] && !%w[container callable_set].include?(entry['kind']) }

      literals = context.flow_result&.literal_containers
      return fact.to_h unless literals&.key?(fact)

      # Store shared arrays once. JSON would otherwise expand every path to a shared member.
      indices = {}.compare_by_identity
      indices[fact] = 0
      pending = [fact]
      arrays = []
      while (array = pending.pop)
        arrays[indices.fetch(array)] = literals.fetch(array).elements.map do |node|
          item = context.argument_fact(node)
          next unless item

          if item.readable_container? && item.summary['type'] == 'array' && literals.key?(item)
            indices[item] ||= begin
              pending << item
              indices.size
            end
          elsif item.exact && item.kind == :container && item.summary&.[]('type') == 'hash'
            hash_argument_fact(item, context, metadata)
          elsif %i[container callable_set].include?(item.kind)
            compact_receiver_fact(item)
          elsif item.exact
            item.to_h if !returned || item.exact_instance_types? || item.exact_class_object?
          elsif context.default_expression && item.origin == 'unbound_local'
            default_member_input(item, context, metadata)
          else
            key = @collection_flow.record_argument_result(metadata, "item:#{node.location.start_offset}", node, item)
            source = parameter_slot(node, context, item) || parameter_alternatives(node, context, item) unless context.default_expression
            input = @collection_flow.possible_receivers(item) || item.to_h
            input.merge({ 'argument_result' => key, 'parameter' => source }.compact)
          end
        end
      end
      fact.to_h.merge('summary' => { 'type' => 'array', 'arrays' => arrays })
    end

    def hash_argument_fact(fact, context, metadata)
      value = argument_value_fact(nil, context, fact)
      entries = value.dig('summary', 'entries')
      return value unless entries && (literal = context.flow_result&.literal_containers&.[](fact))

      if literal.is_a?(Prism::HashNode)
        literal = literal.elements.to_h do |pair|
          kind = pair.key.is_a?(Prism::SymbolNode) ? 'symbol' : 'string'
          [[kind, pair.key.unescaped], pair.value]
        end
      end
      literal.each do |(kind, name), node|
        next if fact.summary.dig('entries', kind, name, 'exact')

        item = context.argument_fact(node)
        if context.default_expression && item&.origin == 'unbound_local'
          entries.fetch(kind)[name] = default_member_input(item, context, metadata)
          next
        end

        input = @collection_flow.element_value(node, context, metadata)
        if input && item && !context.default_expression
          slot = parameter_slot(node, context, item) || parameter_alternatives(node, context, item)
          input['parameter'] = slot if slot
        end
        entries.fetch(kind)[name] = input
      end
      value
    end

    def default_member_input(item, context, signature)
      name = item.summary.fetch('local')
      parameter, position = parameter_binding(context.method_parameters, name.to_sym, before_destructuring: true)
      return unless parameter && parameter.location.end_offset <= context.default_expression.location.start_offset

      # Keep one slot per earlier parameter so repeated references cannot expand the defaults into a tree.
      (signature['default_inputs'] ||= {})[name] ||= bound_parameter_slot(parameter, position, context)
      { 'kind' => 'unknown', 'default_input' => name }
    end

    def argument_value_fact(argument, context, fact = context.argument_fact(argument))
      return fact.to_h if fact&.exact_class_object? || (fact&.readable_container? && fact.summary['type'] == 'array')

      if fact&.exact && fact.kind == :container && fact.summary&.[]('type') == 'hash' && (entries = fact.summary['entries'])
        entries = entries.transform_values do |group|
          group.transform_values { |item| item if %w[instance_types class_object].include?(item['kind']) || item.dig('summary', 'receiver_choices') }
        end
        return fact.to_h.merge('summary' => fact.summary.merge('entries' => entries))
      end
      return compact_receiver_fact(fact) if fact&.exact
      return @collection_flow.possible_receivers(fact) if fact
      return unless argument.is_a?(Prism::CallNode) && argument.name == :new

      target = classify_receiver(argument, context)
      ValueFact.instance_types([target[:name]]).to_h if target[:kind] == :instance && target[:name]
    end

    def parameter_alternatives(argument, context, fact)
      return unless context.method_parameters || context.method_captures

      inputs = @collection_flow.alternatives(fact)
      return unless inputs

      sources = inputs.filter_map { |input| parameter_slot(argument, context, input)&.merge('possible' => true) }
      { 'alternatives' => sources.uniq } if sources.any?
    end

    def parameter_slot(operand, context, fact)
      return fact.summary.dup if fact&.origin == 'rest_element'

      owner = fact.summary['parameter_owner'] if fact&.origin == 'unbound_local'
      captured = owner && owner != context.current_caller_id
      context = @parameter_contexts&.[](owner) if captured
      return unless context

      parameter, position = argument_parameter(operand, context, fact)
      return unless parameter

      slot = bound_parameter_slot(parameter, position, context)
      slot['parameter_owner'] = owner if captured
      slot
    end

    def bound_parameter_slot(parameter, position, context)
      position, array_path = position if position.is_a?(Array)
      slot = { 'position' => position }
      slot['array_path'] = array_path if array_path
      record_keyword_override(slot, context, parameter, position) unless array_path
      while parameter.respond_to?(:value)
        trailing = context.method_parameters.posts.size
        slot['trailing'] = trailing if trailing.positive? && position.is_a?(Integer)
        default = parameter_default_fact(parameter.value, context)
        unless default.origin == 'unbound_local'
          value, result = parameter_default_value(parameter.value, context, default)
          slot['default'] = value if value
          slot['default_result'] = result if result
          if default.origin == 'definition_capture' && (sources = parameter_alternatives(parameter.value, context, default))
            slot['default_source'] = sources
          end
          break
        end

        earlier, position = parameter_binding(context.method_parameters, default.summary.fetch('local').to_sym, before_destructuring: true)
        break unless earlier && earlier.location.start_offset < parameter.location.start_offset

        record_keyword_override(slot, context, earlier, position, before: parameter)
        (slot['default_positions'] ||= []) << position
        parameter = earlier
      end
      slot
    end

    def parameter_default_fact(expression, context)
      @parameter_default_facts&.dig([context.current_caller_id, expression.location.start_offset], 0) ||
        flow_result_for(expression, context.lexical_nesting, captures: context.method_captures).return_fact
    end

    def parameter_default_value(expression, context, fact)
      key = [context.current_caller_id, expression.location.start_offset]
      value = @parameter_default_facts&.dig(key, 1)
      return [copy_default_value(value)] if value

      signature = method_signatures[context.current_caller_id]
      result = @collection_flow.record_argument_result(signature, expression.location.start_offset.to_s, expression, fact) if signature && !fact.exact
      [argument_value_fact(expression, context, fact), result]
    end

    def copy_default_value(value, copies = {}.compare_by_identity)
      copies.fetch(value) do
        copies[value] = case value
                        when Hash then value.transform_values { |item| copy_default_value(item, copies) }
                        when Array then value.map { |item| copy_default_value(item, copies) }
                        when String then value.frozen? ? value : value.dup
                        else value
                        end
      end
    end

    def record_keyword_override(slot, context, parameter, position, before: nil)
      return unless position.is_a?(Integer) && parameter.respond_to?(:name) && parameter.name&.start_with?('_')

      name = parameter.name
      keyword = context.method_parameters.keywords.reverse_each.find do |entry|
        next if before && entry.location.start_offset >= before.location.start_offset

        entry.is_a?(Prism::OptionalKeywordParameterNode) && entry.name == name
      end
      return unless keyword

      expression = keyword.value
      # An omitted computed keyword default writes the first local for a repeated name.
      fact = parameter_default_fact(expression, context)
      value, result = parameter_default_value(expression, context, fact)
      return unless value || result

      (slot['keyword_overrides'] ||= {})[position.to_s] = result ? [name.to_s, value, result] : [name.to_s, value]
    end

    def parameter_name(operand, context, fact)
      return fact.summary.fetch('local').to_sym if fact&.origin == 'unbound_local'
      return if fact

      name = case operand&.type
             when :local_variable_read_node then operand.name
             when :it_local_variable_read_node then FlowInterpreter::IT_PARAMETER
             end
      name unless context.shadowed_parameters&.include?(name)
    end

    def argument_parameter(operand, context, fact)
      parameters = context.method_parameters
      return unless parameters && (name = parameter_name(operand, context, fact))

      parameter_binding(parameters, name)
    end

    def parameter_binding(parameters, name, before_destructuring: false)
      indices = (@parameter_bindings ||= {}.compare_by_identity)
      bindings = indices[parameters] ||= index_parameter_bindings(parameters)
      bindings = @default_bindings.fetch(parameters, bindings) if before_destructuring && @default_bindings
      bindings[name]
    end

    def index_parameter_bindings(parameters)
      case parameters.type
      when :it_parameters_node
        return { FlowInterpreter::IT_PARAMETER => [parameters, 0] }
      when :numbered_parameters_node
        return parameters.maximum.times.to_h { |index| [:"_#{index + 1}", [parameters, index]] }
      end

      bindings = {}
      destructured = nil
      parameters.requireds.each_with_index do |parameter, index|
        if parameter.is_a?(Prism::MultiTargetNode)
          (destructured ||= []) << [parameter, index]
        else
          bindings[parameter.name] ||= [parameter, index]
        end
      end
      parameters.optionals.each_with_index do |parameter, index|
        bindings[parameter.name] ||= [parameter, parameters.requireds.size + index]
      end
      parameters.posts.each_with_index do |parameter, index|
        position = index - parameters.posts.size
        if parameter.is_a?(Prism::MultiTargetNode)
          (destructured ||= []) << [parameter, position]
        else
          bindings[parameter.name] ||= [parameter, position]
        end
      end
      parameters.keywords.each { |parameter| bindings[parameter.name] ||= [parameter, parameter.name.to_s] }
      if destructured
        # Defaults read the ordinary binding before the pattern assigns any locals.
        (@default_bindings ||= {}.compare_by_identity)[parameters] = bindings.dup
        destructured.each { |parameter, position| index_destructured_parameter(bindings, parameter, position, []) }
      end
      bindings
    end

    def index_destructured_parameter(bindings, parameter, position, path)
      if parameter.is_a?(Prism::RequiredParameterNode)
        bindings[parameter.name] = [parameter, [position, path]]
      elsif parameter.is_a?(Prism::MultiTargetNode) && path.size < FlowInterpreter::MAX_ATOMS
        parameter.lefts.each_with_index { |part, index| index_destructured_parameter(bindings, part, position, path + [index]) }
        rest = parameter.rest
        bindings.delete(rest.expression.name) if rest.is_a?(Prism::SplatNode) && rest.expression
        parameter.rights.each_with_index do |part, index|
          from_end = index - parameter.rights.size
          minimum = parameter.lefts.size + index
          index_destructured_parameter(bindings, part, position, path + [[from_end, minimum]])
        end
      end
    end
  end
end
