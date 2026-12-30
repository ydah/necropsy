# frozen_string_literal: true

module Necropsy
  class AstScanner
    private

    def resolve_deferred_module_function_sources
      return if deferred_module_functions.empty?

      definitions = deferred_module_functions.values.to_h { |id| [id, []] }
      nodes.each do |definition|
        definitions[definition.symbol_id]&.push(definition.graph_id) if definition.kind == :instance_method
      end
      deferred_module_functions.each do |copy_id, instance_id|
        sources = definitions.fetch(instance_id)
        module_function_sources[copy_id] = sources
        signatures = sources.filter_map { |source_id| method_signatures[source_id] }.uniq
        method_signatures[copy_id] = signatures.first if signatures.one?
      end
    end

    def copy_module_function_call_sites
      return if module_function_sources.empty?

      calls = {}
      module_function_sources.each_value { |sources| sources.each { |id| calls[id] ||= [] } }
      call_sites.each { |site| calls[site.caller_id]&.push(site) }
      module_function_sources.each do |copy_id, source_ids|
        source_ids.each do |source_id|
          copies = calls.fetch(source_id).map do |site|
            derived_call_site(
              site, derivation: :module_function, caller_id: copy_id, metadata: { 'module_function' => true }
            )
          end
          call_sites.concat(copies)

          ids = copies.to_h { |site| [site.metadata['derived_from_call_site_id'], site.call_site_id] }
          signature = method_signatures[copy_id]
          method_signatures[copy_id] = remap_argument_sources(signature.dup, ids) if signature&.key?('argument_result_ids')
          copies.each do |site|
            receiver_id = site.metadata['receiver_call_site_id']
            site.metadata['receiver_call_site_id'] = ids.fetch(receiver_id, receiver_id) if receiver_id
            remap_argument_sources(site.metadata, ids)
          end
        end
      end
    end

    def remap_argument_sources(arguments, ids)
      %w[collection_argument_source_ids argument_result_ids].each do |key|
        sources = arguments[key]
        next unless sources

        arguments[key] = sources.transform_values do |source|
          source.is_a?(Array) ? source.map { |id| ids.fetch(id, id) } : ids.fetch(source, source)
        end
      end
      if (fallback = arguments['unexpanded_positional_arguments'])
        arguments['unexpanded_positional_arguments'] = remap_argument_sources(fallback.dup, ids)
      end
      if (variants = arguments['conversion_arguments'])
        arguments['conversion_arguments'] = variants.map { |variant| remap_argument_sources(variant.dup, ids) }
      end
      arguments
    end

    def visit(node, context)
      return unless node.respond_to?(:child_nodes)

      if FlowInterpreter::MUTATING_INDEX_NODES.include?(node.type) || node.is_a?(Prism::DefNode) || node.is_a?(Prism::SingletonClassNode)
        receiver = node.is_a?(Prism::SingletonClassNode) ? node.expression : node.receiver
        @collection_flow.opaque_element_write(node, receiver, context) if receiver
      end
      case node
      when Prism::ClassNode, Prism::ModuleNode
        visit_namespace(node, context)
      when Prism::DefNode
        visit_def(node, context)
      when Prism::CallNode
        visit_call(node, context)
      when Prism::SelfNode
        signature = method_signatures[context.current_caller_id]
        signature['uses_self'] = true if signature
      when Prism::YieldNode
        @collection_flow.record_arguments(node, context)
        visit_children(node, context)
      when Prism::ArrayNode, Prism::HashNode
        @collection_flow.record_container(node, context)
        visit_children(node, context)
      when Prism::LambdaNode
        @collection_flow.record_block_result(node, context)
        @collection_flow.conditional_flow(context.flow_result, repeating: true) do
          visit_children(node, block_parameter_context(node, context.dup))
        end
      when Prism::AliasMethodNode
        visit_alias_method_node(node, context)
      when Prism::UndefNode
        kind = context.singleton_scope ? :constant : :instance
        record_method_change(node, context, :undef_method, node.names, Array(context.owner), kind)
        visit_children(node, context)
      when Prism::InterpolatedStringNode, Prism::InterpolatedSymbolNode
        visit_interpolation(node, context)
      when Prism::SplatNode
        record_syntax_call(node.expression, context, 'to_a', 'splat')
        visit_children(node, context)
      when Prism::AssocSplatNode
        record_syntax_call(node.value, context, 'to_hash', 'keyword_splat')
        visit_children(node, context)
      when Prism::BlockArgumentNode
        record_block_argument(node.expression, context)
        visit_children(node, context)
      when Prism::MultiWriteNode
        @collection_flow.possible_read(node.value, context)
        record_syntax_call(node.value, context, 'to_ary', 'multiple_assignment')
        visit_children(node, context)
      when Prism::SuperNode, Prism::ForwardingSuperNode
        visit_super(node, context)
      when Prism::SingletonClassNode
        visit_singleton_class(node, context)
      when Prism::ConstantWriteNode, Prism::ConstantPathWriteNode
        @collection_flow.escape(node.value, context.flow_result&.fact_for(node.value))
        visit_constant_write(node, context)
      when Prism::InstanceVariableWriteNode, Prism::ClassVariableWriteNode, Prism::GlobalVariableWriteNode
        @collection_flow.escape(node.value, context.flow_result&.fact_for(node.value))
        visit_children(node, context)
      else
        visit_generic_node(node, context)
      end
    end

    def visit_generic_node(node, context)
      unless ANCESTRY_CONTROL_FLOW_TYPES.include?(node.type)
        if node.type.end_with?('_and_write_node', '_or_write_node') || (node.is_a?(Prism::CallOperatorWriteNode) && node.safe_navigation?)
          node.compact_child_nodes.each { |child| visit(child, context) unless child.equal?(node.value) }
          return @collection_flow.conditional_flow(context.flow_result) { visit(node.value, context) }
        end
        if node.is_a?(Prism::BeginNode) && node.rescue_clause
          return @collection_flow.conditional_flow(context.flow_result) { visit_children(node, context) }
        end

        return visit_children(node, context)
      end

      if node.is_a?(Prism::ForNode)
        record_syntax_call(node.collection, context, 'each', 'for')
      elsif node.is_a?(Prism::CaseNode) && node.predicate
        node.conditions.each do |clause|
          clause.conditions.each { |condition| record_syntax_call(condition, context, '===', 'when') }
        end
      end
      nested_context = context.dup
      nested_context.static_ancestry = false
      nested_context = block_parameter_context(node, nested_context) if node.is_a?(Prism::BlockNode)
      repeating = %i[block_node for_node until_node while_node].include?(node.type)
      @collection_flow.conditional_flow(context.flow_result, repeating: repeating) { visit_children(node, nested_context) }
    end

    def block_parameter_context(node, context)
      return context unless context.method_parameters

      names = node.locals
      names += [FlowInterpreter::IT_PARAMETER] if node.parameters&.type == :it_parameters_node
      return context if names.empty?

      context.shadowed_parameters = Array(context.shadowed_parameters) | names
      context
    end

    def visit_interpolation(node, context)
      node.parts.each do |part|
        visit(part, context)
        fact = context.flow_result&.fact_for(part)
        break if fact&.origin == 'interpolation_control_transfer'

        operand = case part
                  when Prism::EmbeddedStatementsNode then part.statements&.body&.last
                  when Prism::EmbeddedVariableNode then part.variable
                  end
        operand = operand.body&.body&.last while operand.is_a?(Prism::ParenthesesNode)
        fact ||= context.flow_result&.conversion_facts&.[](operand)
        if fact&.origin == 'call_result'
          @collection_flow.convert_result(operand, fact, 'to_s', false)
        elsif (alternatives = @collection_flow.alternatives(fact))
          alternatives.each { |input| @collection_flow.convert_result(operand, input, 'to_s', true) if input.origin == 'call_result' }
        end
        record_syntax_call(operand, context, 'to_s', 'interpolation', fact)
      end
    end

    def record_syntax_call(operand, context, message, operation, fact = context.flow_result&.fact_for(operand))
      return if !operand || operand.is_a?(Prism::SplatNode)

      fact ||= context.flow_result&.conversion_facts&.[](operand)
      if (alternatives = @collection_flow.alternatives(fact))
        return alternatives.each { |input| record_syntax_call(operand, context, message, operation, input) }
      end

      input = fact
      if operation == 'splat' && fact&.kind == :nil && class_data.key?('NilClass')
        instantiated_classes << 'NilClass'
        fact = ValueFact.instance_types(['NilClass'])
      end
      if fact&.exact_instance_types? || fact&.exact_class_object?
        owners = fact.values.select { |owner| class_data.key?(owner) }
        kind = fact.kind == :instance_types ? :instance : :constant
      else
        receiver = classify_receiver(operand, context)
        owners = class_data.key?(receiver[:name]) ? [receiver[:name]] : []
        kind = receiver[:kind]
      end

      if owners.empty?
        return unless %w[each to_a].include?(message)

        return @collection_flow.record_syntax_read(operand, fact) do
          emit_syntax_call(operand, context, message, operation, :unknown, [], nil)
        end
      end

      type = operation == 'interpolation' ? 'String' : RubyProtocols::CONVERSION_TYPES[message]
      instance = kind == :instance || (operation == 'interpolation' && kind == :self && context.current_kind == :instance_method)
      if instance && type
        owners.reject! { |owner| native_container?(owner, type) }
        return if owners.empty?
      end
      value_fact = receiver ? receiver[:value_fact] : fact.to_h.merge('values' => owners)
      site = emit_syntax_call(operand, context, message, operation, kind, owners, value_fact)
      @collection_flow.record_splat_conversion(operand, input, site) if %w[splat keyword_splat].include?(operation)
    end

    def returned_entries(flow, source)
      if source.exact && (entries = source.summary&.[]('entries'))
        return [entries.values, false] if source.summary['type'] == 'array'

        return [entries.fetch('symbol'), entries.fetch('string')]
      end

      literal = flow.literal_containers&.[](source)
      case literal
      when Prism::ArrayNode
        [literal.elements.map { |node| flow.fact_for(node).to_h }, false]
      when Hash
        entries = { 'symbol' => {}, 'string' => {} }
        literal.each { |(kind, key), node| entries.fetch(kind)[key] = flow.fact_for(node).to_h }
        entries.values
      end
    end

    def record_returned_arguments(signature, context, result)
      flow = context.flow_result
      signature['returned_readers'] = flow.returned_readers if flow.returned_readers
      sources = @collection_flow.alternatives(result) || [result]
      choices = sources.map { |source| returned_entries(flow, source) }
      return if choices.empty? || choices.include?(nil)

      values, strings = choices.first
      if choices.one? && flow.literal_containers&.key?(result)
        metadata = method_signatures.fetch(context.current_caller_id)
        if values.is_a?(Array) && values.any? { |item| !item['exact'] || item['kind'] == 'container' }
          signature['returned_array'] = array_argument_fact(result, context, metadata, returned: true)
        elsif strings && (values.values + strings.values).any? { |item| !item['exact'] }
          signature['returned_hash'] = hash_argument_fact(result, context, metadata)
          return
        end
      end
      return unless choices.all? do |entries,|
        (entries.is_a?(Array) ? entries : entries.values).all? { |fact| fact['exact'] || fact['kind'] == 'container' }
      end

      compact = ->(fact) { fact if fact && (%w[instance_types class_object].include?(fact['kind']) || fact.dig('summary', 'receiver_choices')) }
      if choices.size > 1
        arrays = choices.map(&:first)
        return unless arrays.all?(Array)

        unless arrays.all? { |entries| entries.size == values.size }
          signature['return_choices'] = arrays.map { |entries| { 'returned_arguments' => compact_returned_array(entries, &compact) } }.uniq
          return
        end

        values = arrays.transpose.map { |inputs| ValueFact.possible_receivers(inputs) }
      end
      if values.is_a?(Array)
        arguments = compact_returned_array(values, &compact)
      else
        arguments = values.transform_values(&compact)
        if strings.any?
          signature['returns_non_symbol_keywords'] = true
          signature['returned_string_entries'] = strings.transform_values(&compact)
        end
      end
      signature['returned_arguments'] = arguments
    end

    def compact_returned_array(values, &)
      arguments = values.map(&)
      arguments[0] = values.first if %w[symbol_set string_set].include?(values.first&.[]('kind'))
      arguments
    end

    def record_block_argument(operand, context, fact = context.flow_result&.fact_for(operand), possible: false, site: nil)
      return unless operand

      fact ||= context.flow_result&.conversion_facts&.[](operand)
      if (choices = @collection_flow.alternatives(fact))
        @collection_flow.convert_result(operand, fact, 'to_proc', true) if fact.origin == 'call_result'
        return choices.each { |choice| record_block_argument(operand, context, choice, possible: true, site: site) }
      end

      slot = parameter_slot(operand, context, fact)
      signature = method_signatures[context.current_caller_id]
      if slot && signature
        slots = (signature['block_conversions'] ||= [])
        slot['possible'] = true if possible
        slot['capture_use_site'] = site.call_site_id if site && slot['parameter_owner']
        slots << slot unless slots.include?(slot)
        return
      end
      if site && fact&.origin == 'possible_collection_input' && project.config.static_analyzers.include?('rta')
        (site.metadata['possible_block_arguments'] ||= []) << fact.to_h
        return
      end
      @collection_flow.convert_result(operand, fact, 'to_proc', possible)
      record_syntax_call(operand, context, 'to_proc', 'block_argument', fact)
    end

    def native_container?(owner, type)
      seen = Set.new
      while owner && seen.add?(owner)
        return true if owner == type

        parents = class_data.dig(owner, :superclass_candidates)
        break if !parents || parents.empty?

        owner = resolve_candidate_group(parents)
      end
      false
    end

    def emit_syntax_call(operand, context, message, operation, kind, owners, value_fact)
      metadata = {
        'original_message' => message, 'implicit_from' => operation, 'receiver_candidates' => owners,
        'arguments' => { 'complete' => true, 'positional_count' => operation == 'when' ? 1 : 0, 'keywords' => [] }
      }
      metadata['implicit_private_dispatch'] = true unless operation == 'for'
      metadata['block_kind'] = 'literal' if operation == 'for'
      metadata['receiver_value_fact'] = value_fact if value_fact
      site = scanned_call_site(
        source_node: operand, context: context, role: :call, message: message,
        receiver_kind: kind, receiver_name: owners.first, metadata: metadata
      )
      call_sites << site
      site
    end

    def visit_namespace(node, context)
      namespace = constant_write_name(node.constant_path, context.lexical_nesting) ||
                  qualify_constant(constant_name(node.constant_path), context.namespace)
      namespace = constant_namespace(constant_facts.fetch(namespace)) || namespace if constant_facts.key?(namespace)
      record_class_info(node, namespace, context)
      if node.is_a?(Prism::ClassNode) && node.superclass
        defer_lifecycle_callbacks(:class, node.superclass, context, [node.superclass])
        visit(node.superclass, context)
      end
      child_context = context.dup
      child_context.namespace = namespace
      child_context.lexical_nesting = [namespace, *context.lexical_nesting].compact.uniq
      child_context.owner = namespace
      child_context.singleton_scope = false
      child_context.visibility = :public
      child_context.module_function = false
      child_context.flow_result = flow_result_for(node.body, child_context.lexical_nesting)
      visit(node.body, child_context)
    end

    def visit_def(node, context)
      owner = context.owner
      owner, receiver_kind = singleton_definition_receiver(node, context) if node.receiver
      if !owner || receiver_kind == :instance
        visit(node.receiver, context) if node.receiver
        record_object_singleton_callback(node, context, owner, receiver_kind) if node.receiver
        details = unresolved_body_details(node, context, :dynamic_singleton_method, node.name.to_s)
        record_semantic_blocker(
          :dynamic_singleton_definition,
          node,
          context,
          'method is defined outside a known class or module table',
          suggested_action: :make_singleton_receiver_static,
          scope_owner: owner, receiver_kind: receiver_kind, details: details
        )
        return
      end

      kind = node.receiver || context.singleton_scope ? :singleton_method : :instance_method
      separator = kind == :singleton_method ? '.' : '#'
      id = "#{owner}#{separator}#{node.name}"
      definition = add_definition(
        symbol_id: id,
        kind: kind,
        source_node: node,
        context: context,
        defined_via: :def,
        owner: owner,
        name: node.name.to_s,
        visibility: node.receiver ? :public : context.visibility
      )
      if kind == :singleton_method && context.static_declaration? &&
         (DEFINITION_MACROS.include?(node.name) || lifecycle_macro?(owner, node.name))
        statements = node.body.is_a?(Prism::StatementsNode) ? node.body.body : []
        direct = statements.filter_map do |statement|
          statement.location.start_offset if statement.is_a?(Prism::SuperNode) || statement.is_a?(Prism::ForwardingSuperNode)
        end
        @definition_macro_overrides[[context.relative_file, owner, node.name]] = { groups: [], direct: direct }
      end
      signature = method_signature(node.parameters)
      signature['conditional_definition'] = true unless context.static_declaration?
      if %i[to_ary to_str].include?(node.name) && node.body.is_a?(Prism::StatementsNode) && node.body.body.one?
        expression = node.body.body.first
        if expression.is_a?(Prism::NilNode)
          signature['conversion_result'] = 'nil'
        elsif node.name == :to_ary && expression.is_a?(Prism::ArrayNode)
          signature['conversion_result'] = 'array' unless expression.breadth_first_search { |child| child.is_a?(Prism::ReturnNode) }
        elsif node.name == :to_str && %i[string_node symbol_node integer_node true_node false_node].include?(expression.type)
          signature['conversion_result'] = 'non_nil'
        end
      end
      method_signatures[definition.graph_id] = signature
      record_module_function_copy(node, context, definition) if kind == :instance_method && context.module_function
      if %i[method_missing respond_to_missing?].include?(node.name)
        uncertainties[definition.graph_id] << "#{owner} defines #{node.name}"
        class_record(owner)[:dynamic] = true
      end
      visit_method_body(node.body, context, definition, node.parameters)
    end

    def visit_method_body(body, context, definition, parameters, captures: nil)
      method_context = context.dup
      method_context.owner = definition.owner
      method_context.current_caller_id = definition.graph_id
      method_context.current_method_name = definition.name
      method_context.method_parameters = parameters
      method_context.method_captures = captures
      method_context.shadowed_parameters = nil
      method_context.current_kind = definition.kind
      method_context.singleton_scope = false
      method_context.visibility = :public
      method_context.module_function = false
      method_context.static_ancestry = false
      (@parameter_contexts ||= {})[definition.graph_id] = method_context if parameters
      early_return = false
      method_context.flow_result = flow_result_for(
        body, method_context.lexical_nesting, parameters: parameters, captures: captures, parameter_owner: parameters && definition.graph_id
      ) do |returns|
        terminal_return = body.is_a?(Prism::StatementsNode) && body.body.last.is_a?(Prism::ReturnNode)
        early_return = !terminal_return || returns.size > 1
      end
      signature = method_signatures.fetch(definition.graph_id)
      exits = visit_default_parameters(parameters, method_context)
      result = method_context.flow_result.return_fact
      if exits
        early_return = true
        joined = ValueFact.unknown(:default_return)
        @collection_flow.record_join(joined, exits << result)
        result = joined
      end
      array = result.readable_container? && result.summary['type'] == 'array'
      if !array && (choices = @collection_flow.alternatives(result))
        returns = choices.map { |value| record_method_return({}, method_context, body, value, early_return: early_return) }.uniq
        signature['return_choices'] = returns if returns.any? { |option| !option.empty? }
      else
        record_method_return(signature, method_context, body, result, early_return: early_return)
      end
      method_context.flow_result.issues.each do |issue|
        uncertainties[definition.graph_id] << "Forward value analysis stopped at #{issue}; affected calls use conservative lookup"
      end
      visit(body, method_context)
      return if signature['relative_constructor_return'] || signature['returned_arguments']

      @collection_flow.record_returned_calls(definition.graph_id, result, fallback: budget_return_call(body, method_context.flow_result))
    ensure
      @parameter_contexts&.delete(definition.graph_id) if parameters
    end

    def budget_return_call(body, flow)
      return unless flow.issues.include?('step_budget') && body.is_a?(Prism::StatementsNode)

      last = body.body.last
      last = last.arguments&.arguments&.first if last.is_a?(Prism::ReturnNode)
      return unless last.is_a?(Prism::CallNode) && last.name == :new

      last if last.receiver.is_a?(Prism::ConstantReadNode) || last.receiver.is_a?(Prism::ConstantPathNode)
    end

    def record_method_return(signature, method_context, body, result, early_return:)
      if result.exact_instance_types? || result.exact_class_object?
        signature['conversion_return'] = result.to_h
      elsif (slot = parameter_slot(nil, method_context, result) || returned_keyword_rest(method_context, result))
        signature['returned_parameter'] = slot
        owner = method_context.current_caller_id
        if result.origin == 'unbound_local' && result.summary['parameter_owner'] == owner
          @collection_flow.record_parameter_return(result, slot, method_signatures.fetch(owner), possible: early_return)
        end
      elsif %w[new allocate].include?(method_context.current_method_name) && CollectionFlow::SUPER_RESULTS.include?(result.origin)
        signature['returns_super'] = true
      elsif result.readable_container?
        record_returned_arguments(signature, method_context, result)
      elsif method_context.current_kind == :singleton_method && result.origin == 'call_result' && body.is_a?(Prism::StatementsNode)
        last = body.body.last
        last = last.arguments&.arguments&.first if last.is_a?(Prism::ReturnNode)
        if last.is_a?(Prism::CallNode) && last.name == :new && (!last.receiver || last.receiver.is_a?(Prism::SelfNode)) &&
           method_context.flow_result.fact_for(last).equal?(result)
          signature['relative_constructor_return'] = true
        end
      end
      signature
    end

    def returned_keyword_rest(context, result)
      parameters = context.method_parameters
      return unless parameters.is_a?(Prism::ParametersNode)

      rest = parameters.keyword_rest
      return unless rest.is_a?(Prism::KeywordRestParameterNode) && rest.name && parameter_name(nil, context, result) == rest.name
      return if context.flow_result.writes_for(result)

      { 'position' => nil, 'keyword_rest' => true }
    end

    def visit_default_parameters(parameters, context)
      return unless parameters.is_a?(Prism::ParametersNode)

      defaults = [*Array(parameters.optionals), *Array(parameters.keywords)].filter_map do |parameter|
        parameter.value if parameter.respond_to?(:value)
      end
      exits = nil
      defaults.each do |default|
        parameter_context = context.dup
        parameter_context.flow_result = flow_result_for(default, context.lexical_nesting, captures: context.method_captures) do |returns|
          (exits ||= []).concat(returns)
        end
        visit(default, parameter_context)
        fact = parameter_context.flow_result.return_fact
        signature = method_signatures[context.current_caller_id]
        parameter_context.default_expression = default
        value = collection_argument_fact(fact, parameter_context, signature) if signature
        mutable_summary = fact.summary && (fact.exact || fact.readable_container?)
        next if mutable_summary && !value

        (@parameter_default_facts ||= {})[[context.current_caller_id, default.location.start_offset]] = [fact, value]
      end
      exits
    end

    def lifecycle_macro?(owner, name)
      MODULE_RELATION_MACROS.include?(name) || (owner == 'Class' && name == :new)
    end

    def lifecycle_receivers(argument, context)
      if argument.is_a?(Prism::SelfNode) && context.owner
        return [context.owner] if context.static_ancestry
        return [:self] if context.current_kind == :singleton_method || class_data.dig(context.owner, :kind) == :module
      end

      fact = context.flow_result&.fact_for(argument)
      return fact.values if fact&.exact_class_object?

      candidates = ancestry_candidates(argument, context.lexical_nesting, context.flow_result)
      return [] if candidates.empty?

      [known_constant_key(candidates) || candidates.first]
    end

    def defer_lifecycle_callbacks(origin, source, context, arguments)
      receivers = arguments.flat_map { |argument| lifecycle_receivers(argument, context) }
      if origin == :new
        receivers = ['Object'] if arguments.empty?
        parent = arguments.first
        if parent && !parent.is_a?(Prism::SelfNode) && !context.flow_result&.fact_for(parent)&.exact_class_object?
          record_semantic_blocker(
            :dynamic_dispatch, source, context, 'Class.new may invoke inherited on a runtime-computed superclass',
            scope_owner: nil, receiver_kind: :constant, details: { 'message' => 'inherited', 'original_message' => 'new' }
          )
        end
      end
      return if receivers.empty?

      location = lifecycle_location(source, context)
      receivers.reverse_each { |receiver| @lifecycle_declarations << [origin, receiver, location] }
    end

    def record_lifecycle_callbacks
      return if @lifecycle_declarations.empty?

      names = LIFECYCLE_HOOKS.values.flatten
      hooks = nodes.select { |node| names.include?(node.name) }.group_by { |node| [node.owner, node.kind] }
      return if hooks.empty?

      available = {}
      @lifecycle_declarations.each do |origin, receiver, location|
        test = location.fetch(:test)
        messages = available[[receiver, test]] ||= lifecycle_hook_names(receiver, hooks, test)
        (LIFECYCLE_HOOKS.fetch(origin) & messages).each do |message|
          emit_lifecycle_callback(origin, receiver, location, message)
        end
      end
    end

    def lifecycle_location(source, context)
      # A Prism node would keep its entire source file alive through the last scan.
      {
        caller_id: context.current_caller_id, file: context.relative_file, test: context.test,
        line: source.location.start_line, structural_digest: context.source_digest(source)
      }
    end

    def emit_lifecycle_callback(origin, receiver, location, message, definition_id: nil, receiver_kind: :constant)
      metadata = {
        'original_message' => origin.to_s, 'implicit_from' => origin.to_s, 'implicit_private_dispatch' => true,
        'arguments' => { 'complete' => true, 'positional_count' => 1, 'keywords' => [] }
      }
      metadata['relative_lifecycle_receiver'] = true if receiver == :self
      metadata['physical_target_definition_id'] = definition_id if definition_id
      call_site_emitter.emit_at(
        **location,
        role: :call, message: message, append: true,
        receiver_kind: receiver == :self ? :self : receiver_kind, receiver_name: receiver == :self ? nil : receiver,
        metadata: metadata
      )
    end

    def lifecycle_hook_names(receiver, hooks, test)
      return hooks.values.flatten.filter_map { |hook| hook.name if test || !hook.test } if receiver == :self

      methods = []
      [receiver, *convention_ancestors(receiver, [])].each do |owner|
        methods.concat(hooks.fetch([owner, :singleton_method], []))
        each_mixin(owner, %i[singleton_includes singleton_prepends], production: !test) do |mixin|
          methods.concat(hooks.fetch([mixin, :instance_method], []))
        end
      end
      methods.filter_map { |hook| hook.name if test || !hook.test }
    end

    def record_convention_callbacks
      frameworks = project.frameworks
      frameworks |= ['rubocop'] if class_data.dig('RuboCop::Cop::Base', :production_class) &&
                                   class_data.dig('RuboCop::Cop::Commissioner', :production_class)
      return if frameworks.empty?

      ancestors = {}
      rubocop = frameworks & ['rubocop']
      cop_ancestors = rubocop.empty? ? {} : rubocop_cop_ancestors
      mixin_hosts = rubocop_mixin_hosts(cop_ancestors.keys)
      nodes.each do |definition|
        next if definition.test

        definition_frameworks = case definition.defined_via
                                when :def then frameworks
                                when :alias_method, :define_method, :define_singleton_method, *NODE_PATTERN_MACROS then rubocop
                                else next
                                end
        next if definition_frameworks.empty?

        host, kind = rubocop_mixin_host(definition, mixin_hosts)
        owner = definition.owner
        hit = convention_rules.method_hit(
          owner: owner, method_name: definition.name, kind: kind || definition.kind,
          ancestors: ancestors[owner] ||= convention_ancestors(owner), frameworks: definition_frameworks,
          rubocop_ancestors: cop_ancestors[host || owner]
        )
        next unless hit

        evidence = { 'type' => 'convention_rule', **hit }
        evidence['host'] = host if host && hit['rule_id'] == ConventionRules::RUBOCOP_EVENT.id
        entrypoint_hints << EntryPoint.new(node_id: definition.graph_id, reason: :convention_callback, evidence: evidence)
      end
    end

    def rubocop_cop_ancestors
      class_data.each_with_object({}) do |(owner, data), cops|
        next unless data[:production_class]

        chain = convention_ancestors(owner, [])
        cops[owner] = chain if chain.intersect?(ConventionRules::RUBOCOP_EVENT.ancestor_patterns)
      end
    end

    def rubocop_mixin_hosts(cops)
      { instance_method: %i[includes prepends], singleton_method: %i[singleton_includes singleton_prepends] }.transform_values do |relations|
        cops.each_with_object({}) do |owner, hosts|
          each_mixin(owner, relations, production: true) do |ancestor|
            hosts[ancestor] ||= owner if class_data.dig(ancestor, :kind) == :module
          end
        end
      end
    end

    def each_mixin(owner, relations, production:, &)
      data = class_data[owner]
      return unless data

      convention_relation_groups(data, relations, production: production).each do |group|
        name = resolve_candidate_group(group)
        yield name
        convention_ancestors(name, %i[includes prepends], production: production).each(&)
      end
    end

    def rubocop_mixin_host(definition, mixin_hosts)
      return unless definition.kind == :instance_method

      mixin_hosts.each do |kind, owners|
        host = owners[definition.owner]
        return [host, kind] if host && ConventionRules.rubocop_callback?(definition.name, kind)
      end
      nil
    end

    def convention_ancestors(owner, relations = %i[includes prepends extends singleton_includes singleton_prepends], production: false)
      ancestors = []
      pending = convention_parent_candidates(class_data[owner], relations, production: production)
      until pending.empty?
        current = pending.shift
        next if ancestors.include?(current)

        ancestors << current
        pending.concat(convention_parent_candidates(class_data[current], relations, production: production))
      end
      ancestors
    end

    def convention_parent_candidates(data, relations, production:)
      return [] unless data

      groups = convention_relation_groups(data, relations, production: production)
      groups.unshift(data[:superclass_candidates])
      groups.flat_map do |candidates|
        candidates.find { |name| class_data.key?(name) } || candidates
      end
    end

    def convention_relation_groups(data, relations, production:)
      groups = relations.flat_map { |relation| data[relation] }
      test_relations = data[:test_module_relations] if production
      groups.reject! { |group| test_relations.key?(group) } if test_relations
      groups
    end

    def visit_call(node, context)
      @collection_flow.opaque_element_write(node, node.receiver, context) if CollectionFlow::TABLE_CHANGES.include?(node.name.to_s)
      if node.safe_navigation?
        fact = context.flow_result&.fact_for(node.receiver)
        return visit(node.receiver, context) if node.receiver.is_a?(Prism::NilNode) || (fact&.kind == :nil && fact.exact)
      end

      handlers = %i[
        handle_unsupported_semantics handle_visibility handle_module_function handle_eval
        handle_define_singleton_method handle_define_method handle_attr_macro handle_delegate
        handle_forwardable handle_alias_method handle_method_removal
      ]
      handled = handlers.lazy.map { |handler| send(handler, node, context) }.find(&:itself)
      if handled
        raise TypeError, "semantic call handler must return AstScanner::CallTraversal, got #{handled.class}" unless
          handled.is_a?(CallTraversal)

        visit_call_children(
          node,
          context,
          visit_receiver: handled.receiver,
          visit_arguments: handled.arguments,
          visit_block: handled.block
        )
        return
      end

      visit_ordinary_call(node, context)
    end

    def visit_ordinary_call(node, context)
      handle_module_relation(node, context)
      callback_block_consumed = handle_rails_callback(node, context)
      handle_graphql_field(node, context)
      if handle_generated_methods(node, context)
        visit_call_children(node, context, visit_block: false)
        return
      end

      call_sites << build_call_site(node, context, reflective: false) if @overridden_sends.include?(node.name)
      sites = build_call_sites(node, context).compact
      record_instantiation(node, context, sites.first)
      record_symbol_reference(node, context)
      record_symbol_to_proc(node, context)
      call_sites.concat(sites)
      returned_calls = context.flow_result&.callable_return_calls
      returned_calls&.[](node)&.each do |expression, fact|
        # Attribute the delegated call to the invocation so factory returns can follow it.
        site = build_call_site(expression, context, source_node: node)
        next unless site

        record_instantiation(expression, context, site)
        call_sites << site
        @collection_flow.record_producer(fact, site)
      end
      record_reflected_method_changes(node, context, sites) if DYNAMIC_SENDS.include?(node.name)
      record_dynamic_dispatch(node, context) if (sites.empty? || sites.first.dynamic) && unresolved_dynamic_dispatch?(node)

      visit_call_children(node, context, visit_block: !callback_block_consumed, site: sites.first)
    end

    def visit_call_children(node, context, visit_receiver: true, visit_arguments: true, visit_block: true, site: nil)
      visit(node.receiver, context) if visit_receiver && node.receiver
      return visit_call_operands(node, context, visit_arguments, visit_block, site) unless node.safe_navigation?

      @collection_flow.conditional_flow(context.flow_result) { visit_call_operands(node, context, visit_arguments, visit_block, site) }
    end

    def visit_call_operands(node, context, visit_arguments, visit_block, site)
      arguments(node).each { |argument| visit(argument, context) } if visit_arguments
      return if visit_block && node.name == :each && visit_definition_loop(node, context)

      if visit_block && node.block.is_a?(Prism::BlockNode) && !(node.name == :times && node.receiver.is_a?(Prism::IntegerNode))
        @collection_flow.record_block_result(node.block, context)
      end
      if visit_block && node.block.is_a?(Prism::BlockNode) && context.current_kind == :singleton_method && (guard = method_name_guard(node))
        context = context.dup
        context.method_name_guard = guard
      end
      if site && node.block.is_a?(Prism::BlockArgumentNode)
        record_block_argument(node.block.expression, context, site: site)
        visit_children(node.block, context)
      elsif node.block && (visit_block || node.block.is_a?(Prism::BlockArgumentNode))
        visit(node.block, context)
      end
    end

    def visit_synthetic_body(body, context, purpose, parameters: nil, method_name: nil)
      source = body || parameters
      return unless source

      synthetic = add_definition(
        symbol_id: "synthetic:#{purpose}:#{context.relative_file}:#{source.location.start_line}",
        kind: :block_entry,
        source_node: source,
        context: context,
        defined_via: purpose,
        owner: context.owner,
        name: purpose,
        visibility: :public
      )
      body_context = context.dup
      body_context.current_caller_id = synthetic.graph_id
      body_context.current_method_name = method_name
      body_context.current_kind = purpose == :dynamic_define_method ? :instance_method : :block_entry
      body_context.static_ancestry = false
      body_context.flow_result = nil
      if %i[dynamic_singleton_method dynamic_define_method dynamic_define_singleton_method].include?(purpose)
        captures = context.flow_result unless purpose == :dynamic_singleton_method
        body_context.method_parameters = parameters
        body_context.method_captures = captures
        body_context.flow_result = flow_result_for(body, context.lexical_nesting, parameters: parameters, captures: captures)
      end
      visit_default_parameters(parameters, body_context)
      visit(body, body_context)
      synthetic
    end

    def record_macro_super(node, context, origin)
      return unless lifecycle_macro?(context.owner, origin)

      override = definition_macro_override(context, origin)
      override[:conditional] = true if override && MODULE_RELATION_MACROS.include?(origin) && !override[:direct].include?(node.location.start_offset)
      if node.is_a?(Prism::SuperNode)
        args = arguments(node)
        defer_lifecycle_callbacks(origin, node, context, args)
        if override && MODULE_RELATION_MACROS.include?(origin) && args.all? { |arg| constant_name(arg) }
          groups = args.reverse.map { |arg| ancestry_candidates(arg, context.lexical_nesting, context.flow_result) }
          override[:groups]&.concat(groups)
          return
        end
        return if args.all? { |arg| constant_name(arg) || arg.is_a?(Prism::SelfNode) || literal_name?(arg) }
      end
      if override && override[:conditional]
        override[:groups] = nil
      else
        @definition_macro_overrides.delete([context.relative_file, context.owner, origin])
      end
    end

    def visit_super(node, context)
      record_symbol_to_proc(node, context)
      method_name = context.current_method_name
      if method_name
        record_macro_super(node, context, method_name.to_sym) if context.current_kind == :singleton_method
        zsuper = node.is_a?(Prism::ForwardingSuperNode)
        metadata = { 'super' => true, 'zsuper' => zsuper }
        if %w[new allocate].include?(method_name) && (fact = context.flow_result&.fact_for(node))
          result = context.flow_result.return_fact
          returns = @collection_flow.alternatives(result) || [result]
          metadata['discarded_super'] = true unless returns.any? { |value| value.equal?(fact) }
        end
        if zsuper
          metadata['arguments'] = incomplete_arguments
          metadata['conversion_arguments'] = implicit_super_arguments(node, context) if method_signatures.key?(context.current_caller_id)
        else
          record_call_arguments(metadata, context, node)
        end
        if !zsuper && RubyProtocols::ENUMERATOR_FACTORIES.include?(method_name)
          metadata['forwarded_enumerator_methods'] = enumerator_methods(arguments(node).first, context)
        end
        site = add_scanned_call_site(
          source_node: node,
          context: context,
          role: :super,
          message: method_name,
          receiver_kind: :super,
          receiver_name: context.owner,
          dynamic: false,
          metadata: metadata
        )
        @collection_flow.record_producer(fact, site) if fact
      elsif context.dynamic_method_details
        context.dynamic_method_details['forwards_super'] = true
      end
      visit_children(node, context)
    end

    def visit_singleton_class(node, context)
      owner = singleton_class_owner(node.expression, context)
      unless owner
        visit(node.expression, context)
        record_semantic_blocker(
          :dynamic_singleton_definition,
          node,
          context,
          'singleton class receiver is not statically bounded',
          suggested_action: :make_singleton_receiver_static,
          force_global: true
        )
        return
      end

      singleton_context = context.dup
      singleton_context.namespace = owner
      singleton_context.owner = owner
      singleton_context.singleton_scope = true
      singleton_context.visibility = :public
      singleton_context.module_function = false
      singleton_context.flow_result = flow_result_for(node.body, singleton_context.lexical_nesting)
      visit(node.body, singleton_context)
    end

    def singleton_class_owner(expression, context)
      return context.owner if expression.is_a?(Prism::SelfNode)

      name = constant_name(expression)
      return unless name

      constant_namespace(constant_fact_for(name, context.lexical_nesting))
    end
  end
end
