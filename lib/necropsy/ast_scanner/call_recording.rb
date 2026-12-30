# frozen_string_literal: true

module Necropsy
  class AstScanner
    private

    def build_call_sites(node, context)
      if DYNAMIC_SENDS.include?(node.name) && !literal_argument(node, index: 0)
        messages = finite_message_names(node, context)
        return messages.map { |message| build_call_site(node, context, message_override: message) } unless messages.empty?
      end

      [build_call_site(node, context)]
    end

    def build_call_site(node, context, message_override: nil, reflective: DYNAMIC_SENDS.include?(node.name))
      message = node.name&.to_s
      dynamic = false
      receiver_fact = context.flow_result&.fact_for(node.receiver)
      container = @collection_flow.literal_owner(node.receiver, receiver_fact)
      receiver = if container
                   { kind: :instance, name: container, candidates: [container] }
                 else
                   class_object_receiver(receiver_fact, node.name) || classify_receiver(node.receiver, context)
                 end
      metadata = { 'original_message' => message, 'receiver_candidates' => receiver[:candidates] }
      metadata['core_container'] = true if container
      metadata['implicit_private_dispatch'] = true if receiver[:eval_self] && node.name != :public_send
      metadata['receiver_value_fact'] = receiver[:value_fact] if receiver[:value_fact]
      if receiver_fact&.from_unbound_method?
        receiver = { kind: :instance, name: receiver_fact.summary['bound'] ? 'Method' : 'UnboundMethod' }
        metadata['receiver_candidates'] = [receiver[:name]]
        metadata['unbound_receiver'] = true
      end
      values = record_call_arguments(metadata, context, node, offset: reflective ? 1 : 0)
      metadata['block_kind'] = call_block_kind(node, context)
      if receiver_fact && !receiver_fact.exact && receiver_fact.kind == :unknown && receiver_fact.origin == 'not_a_container'
        metadata['flow_unknown_receiver'] = true
        metadata['flow_unknown_origin'] = receiver_fact.origin
      end
      compact_receiver_fact = compact_receiver_fact(receiver_fact)
      metadata['receiver_value_fact'] = compact_receiver_fact if compact_receiver_fact
      load_reference = load_reference_metadata(node)
      metadata['load_reference'] = load_reference if load_reference

      if reflective
        literal = literal_argument(node, index: 0)
        message = message_override || literal
        dynamic = message.nil?
        metadata['dynamic_dispatch'] = true
        metadata['finite_dynamic_dispatch'] = true if message_override
      end

      unless message
        @collection_flow.record_arguments(node, context)
        @collection_flow.record_call(node, context, nil, receiver_fact)
        return
      end

      if @enumerator_aliases && receiver[:kind] != :constant
        owner = receiver_fact&.exact_instance_types? ? receiver_fact.values.first : receiver[:name]
        factory = @enumerator_aliases.dig(owner, message)
        metadata['enumerator_alias'] = factory if factory
      end
      if factory || RubyProtocols::ENUMERATOR_FACTORIES.include?(message)
        offset = metadata['dynamic_dispatch'] ? 1 : 0
        metadata['enumerator_methods'] = enumerator_methods(values[offset], context)
        metadata['enumerator_arguments'] = call_arguments(values, offset: offset + 1, complete: metadata['arguments']['complete'])
        count = values[offset + 1]
        metadata['enumerator_limit'] = count.value if count.is_a?(Prism::IntegerNode) && metadata['enumerator_methods'].intersect?(%w[first take])
      end
      site = scanned_call_site(
        source_node: node,
        context: context,
        role: :call,
        message: message,
        receiver_kind: receiver.fetch(:kind),
        receiver_name: receiver[:name],
        dynamic: dynamic,
        metadata: metadata
      )
      @collection_flow.record_arguments(node, context, site, values)
      @collection_flow.record_call(node, context, site, receiver_fact)
      site
    end

    def record_call_arguments(metadata, context, node, offset: 0)
      if (variants = @collection_flow.splat_variants(node, context))
        metadata['conversion_arguments'] = variants.map do |values|
          variant = context.dup
          variant.flow_result = context.flow_result.with(value_facts: context.flow_result.value_facts.merge(values))
          arguments = { 'possible_arguments' => true }
          record_expanded_arguments(arguments, variant, node, offset)
          arguments
        end
      end
      record_expanded_arguments(metadata, context, node, offset)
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
      return [{ 'arguments' => call_arguments([]) }] unless parameters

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
          record_rest_writes(metadata, metadata.fetch('forwarded_rest'), context, locals[parameters.rest.name]) unless forwarding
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
          metadata['forwarded_keywords_except'] = signature_keywords
          record_keyword_writes(metadata, context, locals[parameters.keyword_rest.name], keywords) unless forwarding
        end
      end

      parameters.keywords.each do |parameter|
        name = parameter.name.to_s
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
      @collection_flow.record_argument_result(metadata, index, nil, fact) if !value && fact.origin == 'call_result'
      unless fact.exact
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
      parameters = context.method_parameters
      return unless parameters

      if argument.is_a?(Prism::ForwardingArgumentsNode)
        metadata['forwarded_keywords_except'] = []
      elsif !forwarded_rest?(parameters.rest, argument.expression, context)
        return
      end

      rest = metadata['forwarded_rest'] ||= {
        'indices' => [], 'leading' => parameters.requireds.size + parameters.optionals.size, 'trailing' => parameters.posts.size
      }
      record_rest_writes(metadata, rest, context, context.flow_result&.fact_for(argument.expression)) if argument.is_a?(Prism::SplatNode)
      rest.fetch('indices') << index
    end

    def forwarded_rest?(rest, operand, context)
      return false unless rest.is_a?(Prism::RestParameterNode) || rest.is_a?(Prism::KeywordRestParameterNode)
      return rest.name.nil? unless operand

      rest.name && parameter_name(operand, context, context.flow_result&.fact_for(operand)) == rest.name
    end

    def record_rest_writes(metadata, rest, context, fact)
      writes = context.flow_result&.writes_for(fact)
      return unless writes

      changes = writes.filter_map do |call|
        if call.is_a?(Prism::ArrayNode)
          index = call.elements.index { |element| element.is_a?(Prism::SplatNode) }
          next {
            'prepend' => call.elements.take(index).map { |element| rest_value(metadata, element, context) },
            'append' => call.elements.drop(index + 1).map { |element| rest_value(metadata, element, context) }
          }
        end
        args = arguments(call)
        case call.name
        when :[]=
          next unless args.size == 2 && args.first.is_a?(Prism::IntegerNode)

          { 'store' => args.first.value, 'value' => rest_value(metadata, args.last, context) }
        when :clear then { 'replace' => [] }
        when :concat, :replace
          next unless args.one? && args.first.is_a?(Prism::ArrayNode) && !args.first.contains_splat?

          operation = call.name == :concat ? 'append' : 'replace'
          { operation => args.first.elements.map { |element| rest_value(metadata, element, context) } }
        when :<<, :append, :push, :prepend, :unshift
          next if args.any?(Prism::SplatNode)

          operation = %i[prepend unshift].include?(call.name) ? 'prepend' : 'append'
          { operation => args.map { |arg| rest_value(metadata, arg, context) } }
        end
      end
      rest['writes'] = changes unless changes.empty?
    end

    def rest_value(metadata, node, context)
      fact = context.flow_result.fact_for(node)
      if fact&.origin == 'call_result'
        key = "rest:#{node.location.start_offset}"
        @collection_flow.record_argument_result(metadata, key, node, fact)
        return { 'argument_result' => key }
      end
      parameter_slot(node, context, fact) || argument_value_fact(node, context, fact)
    end

    def record_keyword_writes(metadata, context, fact, keywords)
      writes = context.flow_result&.writes_for(fact)
      return unless writes

      entries = {}
      writes.each do |call|
        args = arguments(call)
        case call.name
        when :[]=, :store
          entries[args.first.unescaped] = args.last if args.size == 2 && args.first.is_a?(Prism::SymbolNode)
        when :delete
          next unless args.first.is_a?(Prism::SymbolNode)

          name = args.first.unescaped
          entries.delete(name)
          metadata['forwarded_keywords_except']&.push(name)
        when :clear
          metadata.delete('forwarded_keywords_except')
          entries.clear
        when :update, :merge!, :replace
          next unless args.one? && !call.block && (args.first.is_a?(Prism::HashNode) || args.first.is_a?(Prism::KeywordHashNode))

          if call.name == :replace
            metadata.delete('forwarded_keywords_except')
            entries.clear
          end
          args.first.elements.each do |pair|
            entries[pair.key.unescaped] = pair.value if pair.is_a?(Prism::AssocNode) && pair.key.is_a?(Prism::SymbolNode)
          end
        end
      end
      entries.each { |name, argument| record_keyword_value(metadata, context, keywords, name, argument) }
      if (arguments = metadata['arguments'])
        metadata['arguments'] = arguments.merge('keywords' => (arguments.fetch('keywords') | entries.keys).sort)
      end
    end

    def record_keyword_value(metadata, context, keywords, name, argument)
      metadata['forwarded_keywords_except']&.push(name)
      metadata['forwarded_parameters']&.delete(name)
      metadata['argument_result_ids']&.delete(name)
      keywords[name] = call_argument_fact(argument, context, metadata, name)
    end

    def record_keyword_arguments(metadata, argument, context)
      keywords = {}
      argument.elements.each do |pair|
        if pair.is_a?(Prism::AssocSplatNode) && forwarded_rest?(context.method_parameters&.keyword_rest, pair.value, context)
          metadata['forwarded_keywords_except'] = context.method_parameters.keywords.map { |parameter| parameter.name.to_s }
          record_keyword_writes(metadata, context, context.flow_result&.fact_for(pair.value), keywords)
        end
        next unless pair.is_a?(Prism::AssocNode) && pair.key.is_a?(Prism::SymbolNode)

        record_keyword_value(metadata, context, keywords, pair.key.unescaped, pair.value)
      end
      keywords.compact!
      metadata['keyword_value_facts'] = keywords unless keywords.empty?
    end

    def call_argument_fact(argument, context, metadata, position)
      fact = context.flow_result&.fact_for(argument)
      if context.method_parameters && (slot = parameter_slot(argument, context, fact))
        (metadata['forwarded_parameters'] ||= {})[position.to_s] = slot
        return
      end
      value = argument_value_fact(argument, context, fact)
      @collection_flow.record_argument_result(metadata, position, argument, fact) if !value && (fact.nil? || fact.origin == 'call_result')
      value
    end

    def argument_value_fact(argument, context, fact = context.flow_result&.fact_for(argument))
      return fact.to_h if fact&.exact_class_object?
      return compact_receiver_fact(fact) if fact&.exact
      return @collection_flow.possible_instances(fact) if fact
      return unless argument.is_a?(Prism::CallNode) && argument.name == :new

      target = classify_receiver(argument, context)
      ValueFact.instance_types([target[:name]]).to_h if target[:kind] == :instance && target[:name]
    end

    def enumerator_methods(selector, context)
      return ['each'] unless selector
      return [selector.unescaped.to_s] if literal_name?(selector)
      if selector.is_a?(Prism::CallNode) && !selector.receiver && %i[__method__ __callee__].include?(selector.name)
        return [context.current_method_name].compact
      end

      finite_argument_names(selector, context)
    end

    def finite_message_names(node, context)
      finite_argument_names(node.arguments&.arguments&.first, context)
    end

    def finite_argument_names(argument, context)
      fact = context.flow_result&.fact_for(argument)
      return [] unless fact&.exact && %i[symbol_set string_set].include?(fact.kind)

      Array(fact.values).map(&:to_s).uniq.sort.first(FlowInterpreter::MAX_ATOMS)
    end

    def load_reference_metadata(node)
      argument_index = case node.name
                       when :require, :require_relative then 0
                       when :autoload then 1
                       else return
                       end
      return unless load_primitive_receiver?(node)

      path = literal_argument(node, index: argument_index)
      path = nil unless usable_load_path?(path)
      suffix = source_directory_load_suffix(arguments(node)[argument_index]) unless path
      { 'kind' => node.name.to_s, 'literal' => !path.nil?, 'path' => path, 'source_directory_suffix' => suffix }.compact
    end

    def source_directory_load_suffix(argument)
      return unless argument.is_a?(Prism::InterpolatedStringNode) && argument.parts.length == 2

      interpolation, suffix = argument.parts
      return unless interpolation.is_a?(Prism::EmbeddedStatementsNode) && suffix.is_a?(Prism::StringNode)

      statements = interpolation.statements&.body
      return unless statements&.one?

      call = statements.first
      return unless call.is_a?(Prism::CallNode) && call.name == :__dir__ && !call.receiver && !call.arguments && !call.block

      path = suffix.unescaped
      path if usable_load_path?(path) && path.start_with?('/') && path.length > 1
    end

    def usable_load_path?(path)
      path&.valid_encoding? && (path.ascii_only? || path.encoding == Encoding::UTF_8) && !path.include?("\0")
    end

    def load_primitive_receiver?(node)
      return true unless node.receiver
      return true if node.receiver.is_a?(Prism::SelfNode)

      receiver = constant_name(node.receiver)
      node.name == :autoload ? !receiver.nil? : receiver == 'Kernel'
    end

    def compact_receiver_fact(fact)
      return unless fact&.exact
      return unless %i[instance_types callable_set container].include?(fact.kind)

      fact.to_h
    end

    def call_block_kind(node, context)
      case node.block
      when nil
        'none'
      when Prism::BlockNode
        'literal'
      when Prism::BlockArgumentNode
        expression = node.block.expression
        return 'nil' if expression.is_a?(Prism::NilNode)

        symbol_block_names(expression, context).empty? ? 'dynamic' : 'symbol_to_proc'
      else
        'dynamic'
      end
    end

    def record_instantiation(node, context, site)
      return record_factory_instantiation(node, context) unless %i[new []].include?(node.name)

      receiver_fact = context.flow_result&.fact_for(node.receiver)
      receiver = class_object_receiver(receiver_fact, node.name) || class_receiver(node.receiver, context)
      return unless receiver[:kind] == :constant

      if node.name == :new && arguments(node).size <= 1 && class_constructor?(node, receiver, context)
        defer_lifecycle_callbacks(:new, node, context, arguments(node))
      end
      Array(receiver[:candidates] || receiver[:name]).each do |name|
        instantiated_classes << name unless receiver[:relative] && class_data.dig(name, :kind) == :module
      end
      record_initialize_call(node, context, receiver, site)
    end

    def class_constructor?(node, receiver, context)
      unless receiver[:name] == 'Class'
        return false unless constant_name(node.receiver) == 'Class'
        return false if known_constant_key(constant_candidates('Class', context.lexical_nesting))
      end

      return false if definition_macro_override(context, :new, 'Class')
      return true unless namespace_factory_overridden?('Class', node, context.file)

      record_semantic_blocker(
        :dynamic_dispatch, node, context, 'Class.new may delegate to a constructor that invokes inherited',
        scope_owner: nil, receiver_kind: :constant, details: { 'message' => 'inherited', 'original_message' => 'new' }
      )
      false
    end

    def class_object_receiver(fact, message)
      return unless fact&.exact_class_object?
      return unless message == :new || fact.values == ['Kernel'] || fact.values.all? { |name| class_data.key?(name) }

      receiver = { kind: :constant, name: fact.values.first, candidates: fact.values }
      receiver[:value_fact] = fact.to_h if fact.values.size > 1
      receiver
    end

    def class_receiver(expression, context)
      receiver = classify_receiver(expression, context)
      return receiver unless context.owner && %i[implicit self].include?(receiver[:kind])

      relative = context.current_kind == :singleton_method ||
                 (context.current_kind == :instance_method && class_data.dig(context.owner, :kind) == :module)
      return receiver unless relative || context.current_caller_id == context.root_id

      { kind: :constant, name: context.owner, candidates: [context.owner], relative: relative }
    end

    def record_initialize_call(node, context, receiver, site)
      return unless node.name == :new

      metadata = site.metadata.slice(
        'arguments', 'argument_value_facts', 'keyword_value_facts', 'argument_result_ids',
        'forwarded_parameters', 'forwarded_rest', 'forwarded_keywords_except', 'unexpanded_positional_arguments', 'conversion_arguments'
      ).merge(
        'original_message' => 'new', 'receiver_candidates' => receiver[:candidates],
        'implicit_from' => 'new', 'implicit_private_dispatch' => true
      )
      metadata['receiver_value_fact'] = receiver[:value_fact] if receiver[:value_fact]
      metadata['relative_constructor_receiver'] = true if receiver[:relative]
      add_scanned_call_site(
        source_node: node,
        context: context,
        role: :initialize,
        message: 'initialize',
        receiver_kind: :instance,
        receiver_name: receiver[:name],
        dynamic: false,
        metadata: metadata
      )
    end

    def record_factory_instantiation(node, context)
      return unless factory_methods.include?(node.name.to_s)

      receiver = classify_receiver(node.receiver, context)
      return unless receiver[:kind] == :constant

      Array(receiver[:candidates] || receiver[:name]).each do |name|
        instantiated_classes << name
      end
    end

    def record_uncertainty(site)
      uncertainties[site.caller_id] << "Dynamic dispatch at #{site.file}:#{site.line}"
    end

    def record_uncertainty_at(node, context)
      uncertainties[context.current_caller_id] << "Dynamic dispatch at #{context.relative_file}:#{node.location.start_line}"
    end

    def record_dynamic_dispatch(node, context)
      record_uncertainty_at(node, context)
      return if arguments(node).empty?

      receiver = dynamic_dispatch_receiver(node, context)
      owners = receiver[:candidates]
      return if owners.empty?

      record_semantic_blocker(
        :dynamic_dispatch, node, context, "#{node.name} method name is computed at runtime",
        scope_owner: owners, receiver_kind: receiver[:kind], suggested_action: :review_receiver_flow,
        details: { 'original_message' => node.name.to_s, 'method_table_self' => receiver[:method_table_self] }
      )
    end

    def dynamic_dispatch_receiver(node, context)
      fact = context.flow_result&.fact_for(node.receiver)
      return { kind: :instance, candidates: fact.values } if fact&.exact_instance_types?
      return { kind: :constant, candidates: fact.values } if fact&.exact_class_object?

      receiver = classify_receiver(node.receiver, context)
      if %i[implicit self].include?(receiver[:kind])
        return self_method_table_receiver(receiver, context, singleton: true) if %i[instance_method singleton_method].include?(context.current_kind)
        return receiver.merge(kind: :constant) if context.current_caller_id == context.root_id && !context.singleton_scope
      elsif %i[constant instance].include?(receiver[:kind])
        return receiver.merge(candidates: [receiver[:name]].compact)
      end

      { candidates: [] }
    end

    def unresolved_dynamic_dispatch?(node)
      DYNAMIC_SENDS.include?(node.name) && literal_argument(node, index: 0).nil?
    end

    def record_parse_errors(root_id, relative, result)
      result.errors.each do |error|
        uncertainties[root_id] << "Parse warning at line #{error.location.start_line}: #{error.message}"
        source_errors << SourceError.new(
          file: relative,
          line: error.location.start_line,
          message: error.message,
          type: error.type
        )
      end
    end

    def record_source_failure(root_id, relative, error)
      file_statuses[relative] = :failed
      uncertainties[root_id] << "Could not parse #{relative}: #{error.message}"
      source_errors << SourceError.new(
        file: relative,
        line: 1,
        message: error.message,
        type: error.class.name.to_sym
      )
    end

    def singleton_definition_receiver(node, context)
      if !node.receiver || node.receiver.is_a?(Prism::SelfNode)
        return [context.owner, context.current_kind == :instance_method ? :instance : :constant]
      end

      return [singleton_class_owner(node.receiver, context), :constant] if constant_name(node.receiver)

      receiver = classify_receiver(node.receiver, context)
      receiver.values_at(:name, :kind)
    end

    def method_kind_and_separator(context)
      context.singleton_scope ? [:singleton_method, '.'] : [:instance_method, '#']
    end

    def update_method_visibility(context, name, visibility, source_node, singleton: false)
      separator = singleton ? '.' : method_kind_and_separator(context).last
      id = "#{context.owner}#{separator}#{name}"
      definitions = nodes
      candidates = visibility_candidates(id, definitions)
      local = candidates.select do |index|
        definition = definitions[index]
        definition.file == context.relative_file && definition.line <= source_node.location.end_line
      end
      index = local.max_by { |candidate| [definitions[candidate].line, definitions[candidate].ordinal] }
      definitions[index] = definitions[index].with(visibility: visibility) if index
      return if index && candidates.one?

      semantic_blockers << Blocker.new(
        kind: :visibility_activation,
        scope_kind: :message,
        scope_value: name,
        source: 'ast_scanner',
        reason: "visibility activation for #{id} depends on repository load order",
        suggested_action: :review_load_order,
        metadata: {
          'caller_domain' => context.test ? 'test' : 'runtime',
          'caller_id' => context.current_caller_id,
          'owner_scope' => [context.owner],
          'receiver_kind' => separator == '.' ? 'constant' : 'instance',
          'visibility' => visibility.to_s,
          'file' => context.relative_file,
          'line' => source_node.location.start_line,
          'message' => name,
          'reason_code' => 'visibility_activation'
        }
      )
    end

    def visibility_candidates(symbol_id, definitions)
      @visibility_candidates ||= {}
      @visibility_indexed_count ||= 0
      @visibility_indexed_count.upto(definitions.length - 1) do |index|
        (@visibility_candidates[definitions[index].symbol_id] ||= []) << index
      end
      @visibility_indexed_count = definitions.length
      @visibility_candidates[symbol_id] || []
    end

    def defer_module_functions(context, names, source_node)
      pending = Set.new
      names.each do |name|
        record_declaration_dependency(source_node, context, name, :module_function, singleton: false)
        copy = add_module_function_definition(context, name, source_node)
        instance_id = "#{context.owner}##{name}"
        deferred_module_functions[copy.graph_id] = instance_id
        pending << instance_id
      end
      (nodes.length - 1).downto(0) do |index|
        definition = nodes[index]
        break unless definition.file == context.relative_file
        next unless definition.kind == :instance_method && pending.delete?(definition.symbol_id)

        nodes[index] = definition.with(visibility: :private)
        break if pending.empty?
      end
    end

    def add_module_function_definition(context, name, source_node)
      add_definition(
        symbol_id: "#{context.owner}.#{name}",
        kind: :singleton_method,
        source_node: source_node,
        context: context,
        defined_via: :module_function,
        owner: context.owner,
        name: name,
        visibility: :public
      )
    end
  end
end
