# frozen_string_literal: true

module Necropsy
  class AstScanner
    private

    def definition_macro_override(context, name, owner = context.owner)
      @definition_macro_overrides[[context.relative_file, owner, name]]
    end

    def index_singleton_macros(node, receiver, nesting, owner, file)
      case node
      when Prism::StatementsNode, Prism::BeginNode
        node.compact_child_nodes.each { |child| index_singleton_macros(child, receiver, nesting, owner, file) }
      when Prism::CallNode
        return unless VISIBILITY_MACROS.include?(node.name)

        arguments(node).each { |child| index_singleton_macros(child, receiver, nesting, owner, file) }
      when Prism::DefNode
        index_macro_override(node, receiver, nesting, owner, file) if !node.receiver && indexed_macro?(node.name)
      end
    end

    def indexed_macro?(name)
      ATTR_MACROS.include?(name) || DEFINE_METHOD_DISPATCH.include?(name) || name == :new
    end

    def index_macro_override(node, receiver, nesting, owner, file)
      local = !receiver || receiver.is_a?(Prism::SelfNode)
      owner = constant_name(receiver) unless local
      return unless owner

      if node.name == :new || (node.is_a?(Prism::CallNode) && literal_argument(node, index: 0) == 'new')
        return if local && !%w[Class Module].include?(owner)

        singleton = node.name == :define_singleton_method || (node.name == :new && !receiver.nil?)
        @namespace_factory_overrides << [owner, local ? nil : nesting, singleton, file, node.location.start_offset]
        return
      end

      forwarding = node.body&.breadth_first_search do |child|
        child.is_a?(Prism::ForwardingSuperNode) || (child.is_a?(Prism::SuperNode) && arguments(child).any? { |arg| !literal_name?(arg) })
      end
      declaration = [file, node.location.start_offset, forwarding ? :forward : :custom]
      (@accessor_overrides[node.name] ||= []) << [owner, local ? nil : nesting, receiver ? '.' : '#', declaration]
    end

    def resolve_accessor_overrides
      @accessor_overrides.transform_values! do |entries|
        entries.each_with_object({}) do |(owner, nesting, separator, declaration), tables|
          owner = constant_namespace(constant_fact_for(owner, nesting)) if nesting
          (tables["#{owner}#{separator}"] ||= []) << declaration if owner
        end
      end
    end

    def accessor_override(node, context, owner, name: node.name, singleton_class: false)
      declarations = @accessor_overrides[name]
      return unless declarations

      tables = []
      owners = singleton_class ? [] : [owner, *convention_ancestors(owner, [])]
      owners.each do |ancestor|
        tables << "#{ancestor}."
        each_mixin(ancestor, %i[singleton_includes singleton_prepends], production: !context.test) { |name| tables << "#{name}#" }
      end
      tables << 'Class#' unless DEFINE_METHOD_DISPATCH.include?(name) && !singleton_class && class_data.dig(owner, :kind) == :module
      tables << 'Module#'
      may_run_later = DEFINE_METHOD_DISPATCH.include?(name) && context.current_caller_id != context.root_id
      tables.each do |table|
        declarations[table]&.reverse_each do |file, offset, mode|
          next if file == context.file && offset >= node.location.start_offset && !may_run_later
          next if !context.test && project.test_file?(file)

          return mode
        end
      end
      nil
    end

    def visit_definition_loop(node, context)
      return unless node.receiver.is_a?(Prism::ArrayNode) && arguments(node).empty? && node.block.is_a?(Prism::BlockNode)
      return unless context.owner && context.static_declaration?

      elements = node.receiver.elements
      return unless elements.size.between?(1, FlowInterpreter::MAX_ATOMS)
      return unless elements.all? { |item| literal_name?(item) && item.type == elements.first.type && item.unescaped.valid_encoding? }

      block = node.block
      return unless block.parameters.is_a?(Prism::BlockParametersNode) && block.parameters.locals.empty?

      parameters = block.parameters.parameters
      parameter = parameters&.requireds&.first
      return unless parameter.is_a?(Prism::RequiredParameterNode) && parameters.compact_child_nodes.one?
      return unless block.body.is_a?(Prism::StatementsNode) && block.body.body.one?

      call = block.body.body.first
      return unless call.is_a?(Prism::CallNode) && !call.receiver && LITERAL_DEFINITION_MACROS.include?(call.name)
      return if context.singleton_scope && call.name == :define_singleton_method

      argument = arguments(call).first
      return unless arguments(call).one? && argument.is_a?(Prism::LocalVariableReadNode) && argument.name == parameter.name

      selectors = captured_selectors(call.block, parameter.name)
      return unless selectors

      kind = elements.first.is_a?(Prism::SymbolNode) ? :symbol_set : :string_set
      nested = context.dup
      nested.static_ancestry = false
      if !context.singleton_scope && definition_macro_override(context, call.name)
        fact = ValueFact.new(kind: kind, values: elements.map(&:unescaped), origin: :literal)
        nested.flow_result = FlowResult.new(value_facts: selectors.transform_values { fact })
        visit_ordinary_call(call, nested)
        return true
      end

      handler = call.name == :define_method ? method(:handle_define_method) : method(:handle_define_singleton_method)
      elements.each do |item|
        fact = ValueFact.new(kind: kind, values: [item.unescaped], origin: :literal)
        nested.flow_result = FlowResult.new(value_facts: selectors.transform_values { fact })
        handler.call(call, nested, method_name: item.unescaped)
      end
    end

    def captured_selectors(block, name)
      return unless block.is_a?(Prism::BlockNode) && !block.locals.include?(name)

      selectors = {}.compare_by_identity
      pending = block.compact_child_nodes
      until pending.empty?
        node = pending.pop
        case node
        when Prism::BlockNode, Prism::LambdaNode, Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode
          return
        when Prism::CallNode
          argument = arguments(node).first
          if DYNAMIC_SENDS.include?(node.name) && argument.is_a?(Prism::LocalVariableReadNode) && argument.name == name && argument.depth == 1
            selectors[argument] = true
          end
        else
          return if node.respond_to?(:name) && node.name == name && !selectors.key?(node)
        end
        pending.concat(node.compact_child_nodes)
      end
      selectors
    end

    def handle_define_method(node, context, method_name: nil)
      offset = definition_name_offset(node, context, :define_method)
      return false unless offset

      args = arguments(node).drop(offset)
      tables = method_table_receivers(node, context)
      table = tables.first if tables.one?
      owner, receiver_kind = define_method_table(table, node, context)
      if owner && offset == 1 && accessor_override(node, context, owner, singleton_class: receiver_kind == :constant)
        call_sites << build_call_site(node, context, reflective: false)
        return handled_call(block: true)
      end
      return false if owner && accessor_override(node, context, owner, name: :define_method, singleton_class: receiver_kind == :constant)
      return false if !owner && classify_receiver(node.receiver, context)[:kind] == :instance

      return false unless args.size == 2 || (args.one? && node.block)

      block = node.block if args.one?
      method_name ||= literal_value(args.first) if literal_name?(args.first)

      unless owner && method_name
        call_sites.concat(build_call_sites(node, context).compact) unless owner
        kind = receiver_kind == :constant ? :singleton_method : :instance_method
        record_method_lifecycle_event(context, node, :add, owner, kind, nil) if owner
        record_unresolved_define_method(node, context, block, owner, receiver_kind, method_name, args.first)
        return handled_call
      end

      singleton_scope = receiver_kind == :constant
      same_table = owner == context.owner && singleton_scope == context.singleton_scope
      kind, separator = singleton_scope ? [:singleton_method, '.'] : [:instance_method, '#']
      definition = add_definition(
        symbol_id: "#{owner}#{separator}#{method_name}",
        kind: kind,
        source_node: node,
        context: context,
        defined_via: :define_method,
        owner: owner,
        name: method_name,
        visibility: same_table ? context.visibility : :public
      )
      record_module_function_copy(node, context, definition) if same_table && context.module_function

      visit_definition_block(block, context, definition)
      handled_call
    end

    def definition_name_offset(node, context, macro)
      return 0 if node.name == macro
      return unless DYNAMIC_SENDS.include?(node.name)

      1 if declaration_names(arguments(node).first, context) == [macro.to_s]
    end

    def define_method_table(table, node, context)
      return unless table

      owner = table[:name]
      return unless owner && (class_data.key?(owner) || CORE_CONSTANTS.include?(owner))
      return if table[:method_table_self] && table[:method_table_self] != 'singleton_method'
      return if table[:eval_self] && context.current_kind == :instance

      if table[:singleton_class]
        return [owner, :constant] if table[:kind] == :constant
      elsif %i[instance constant].include?(table[:kind])
        receiver = node.receiver
        return if receiver.is_a?(Prism::CallNode) && receiver.name == :new

        return [owner, table[:kind]]
      end
      nil
    end

    def record_unresolved_define_method(node, context, block, owner, receiver_kind, name, argument)
      purpose = receiver_kind == :constant ? :dynamic_define_singleton_method : :dynamic_define_method
      details = unresolved_body_details(block, context, purpose, name, owner, argument)
      details['message'] = name if name
      reason = owner ? 'define_method name is not statically bounded' : 'define_method receiver is not statically bounded'
      record_semantic_blocker(
        :dynamic_definition,
        node,
        context,
        reason,
        suggested_action: owner ? :make_method_name_literal : :make_singleton_receiver_static,
        receiver_kind: receiver_kind, scope_owner: owner, details: details
      )
    end

    def handle_define_singleton_method(node, context, method_name: nil)
      offset = definition_name_offset(node, context, :define_singleton_method)
      return false unless offset

      if offset.positive?
        call_sites << build_call_site(node, context, reflective: false) if @overridden_sends.include?(node.name)
        call_sites.concat(build_call_sites(node, context).compact)
      end
      block = node.block
      owner, receiver_kind = singleton_definition_receiver(node, context)
      method_name ||= literal_argument(node, index: offset)
      unless owner && method_name && receiver_kind == :constant
        record_object_singleton_callback(node, context, owner, receiver_kind)
        body_owner = owner if receiver_kind == :constant
        details = unresolved_body_details(block, context, :dynamic_define_singleton_method, method_name, body_owner, arguments(node)[offset])
        record_semantic_blocker(
          :dynamic_singleton_definition,
          node,
          context,
          'define_singleton_method targets an individual object or a runtime-computed method',
          suggested_action: :make_singleton_definition_static,
          scope_owner: owner, receiver_kind: receiver_kind, details: details
        )
        return handled_call
      end

      id = "#{owner}.#{method_name}"
      definition = add_definition(
        symbol_id: id,
        kind: :singleton_method,
        source_node: node,
        context: context,
        defined_via: :define_singleton_method,
        owner: owner,
        name: method_name,
        visibility: :public
      )
      visit_definition_block(block, context, definition)
      handled_call
    end

    def method_name_affixes(argument)
      return unless argument.is_a?(Prism::InterpolatedSymbolNode) || argument.is_a?(Prism::InterpolatedStringNode)

      parts = argument.parts
      affixes = [parts.first, parts.last].map do |part|
        part.is_a?(Prism::StringNode) && part.unescaped.ascii_only? ? part.unescaped : ''
      end
      affixes unless affixes.all?(&:empty?)
    end

    def unresolved_body_details(node, context, purpose, name, owner = nil, argument = nil)
      return {} unless node.is_a?(Prism::DefNode) || node.is_a?(Prism::BlockNode)

      details = {}
      details['message'] = name if name
      if !name && (affixes = method_name_affixes(argument))
        details['method_name_affixes'] = affixes
      end
      body_context = context.dup
      body_context.owner = owner
      body_context.dynamic_method_details = details unless name
      parameters = node.parameters if node.is_a?(Prism::DefNode)
      parameters = node.parameters.parameters if node.parameters.is_a?(Prism::BlockParametersNode)
      body = visit_synthetic_body(node.body, body_context, purpose, parameters: parameters, method_name: name)
      details['synthetic_body_definition_id'] = body.graph_id if body
      details
    end

    def visit_definition_block(block, context, definition)
      return unless block.is_a?(Prism::BlockNode)

      parameters = block.parameters
      parameters = parameters.parameters if parameters.is_a?(Prism::BlockParametersNode)
      signature = method_signature(parameters)
      signature['complete'] = false if block.parameters && !parameters
      signature['conditional_definition'] = true unless context.static_declaration?
      method_signatures[definition.graph_id] = signature
      visit_method_body(block.body, context, definition, parameters, captures: context.flow_result)
    end

    def handle_eval(node, context)
      return false unless %i[class_eval class_exec module_eval module_exec instance_eval instance_exec eval].include?(node.name)

      block = node.block
      receiver = classify_receiver(node.receiver, context)
      owner = receiver[:name]
      unless block.is_a?(Prism::BlockNode) && owner && node.name != :eval
        details = unresolved_body_details(block, context, :dynamic_eval, nil)
        record_semantic_blocker(
          :variable_eval,
          node,
          context,
          'Eval receiver or source is not statically bounded',
          suggested_action: :replace_variable_eval,
          scope_owner: node.name == :eval ? nil : owner,
          receiver_kind: %i[instance_eval instance_exec].include?(node.name) ? :constant : nil,
          force_global: node.name == :eval, details: details
        )
        return handled_call
      end

      block_context = context.dup
      block_context.namespace = owner
      block_context.owner = owner
      block_context.current_kind = receiver[:kind] if %i[constant instance].include?(receiver[:kind])
      block_context.singleton_scope = %i[instance_eval instance_exec].include?(node.name)
      block_context.visibility = :public
      block_context.module_function = false
      block_context.static_ancestry = false
      visit_default_parameters(block.parameters.parameters, block_context) if block.parameters.is_a?(Prism::BlockParametersNode)
      visit(block.body, block_context)
      handled_call
    end

    def handle_unsupported_semantics(node, context)
      return false unless %i[refine using].include?(node.name)

      record_semantic_blocker(
        :unsupported_refinement,
        node,
        context,
        "#{node.name} changes lexical method lookup and is not resolved",
        suggested_action: :review_refinement_scope
      )
      handled_call
    end

    def record_semantic_blocker(kind, node, context, reason, suggested_action: :review,
                                scope_owner: context.owner, receiver_kind: nil, force_global: false, details: nil)
      scope_kind = :owner
      scope_value = scope_owner
      if force_global || !scope_owner
        message = details&.fetch('message', nil) unless force_global
        scope_kind = message ? :message : :global
        scope_value = message || '*'
      end
      metadata = {
        'caller_domain' => context.test ? 'test' : 'runtime',
        'caller_id' => context.current_caller_id,
        'semantic_operation' => (node.respond_to?(:name) ? node.name : node.type).to_s,
        'owner_scope' => Array(scope_owner).compact,
        'file' => context.relative_file,
        'line' => node.location.start_line,
        'reason_code' => kind.to_s
      }
      metadata['receiver_kind'] = receiver_kind.to_s if receiver_kind
      metadata.merge!(details) if details
      semantic_blockers << Blocker.new(
        kind: kind,
        scope_kind: scope_kind,
        scope_value: scope_value,
        source: 'ast_scanner',
        reason: reason,
        suggested_action: suggested_action,
        metadata: metadata
      )
    end

    def handle_visibility(node, context)
      return false unless VISIBILITY_MACROS.include?(node.name)

      class_method = node.name.to_s.end_with?('_class_method')
      target = context
      if class_method && node.receiver
        site = build_call_site(node, context)
        call_sites << site
        return handled_call unless %i[constant self].include?(site.receiver_kind) && site.receiver_name

        if site.metadata.dig('receiver_value_fact', 'kind') == 'class_object'
          record_semantic_blocker(
            :visibility_activation, node, context, 'The visibility modifier targets one of several classes',
            scope_owner: site.metadata.fetch('receiver_candidates'), receiver_kind: :constant,
            details: { 'message' => arguments(node).one? ? literal_argument(node, index: 0) : nil,
                       'visibility' => node.name.to_s.delete_suffix('_class_method') }
          )
          return handled_call
        end

        target = context.dup
        target.owner = site.receiver_name
      end
      return false unless target.owner

      visibility = node.name.to_s.delete_suffix('_class_method').to_sym
      args = arguments(node)
      if args.empty?
        unless class_method
          context.visibility = visibility
          context.module_function = false
        end
        return handled_call
      end

      args = args.first.elements if args.one? && args.first.is_a?(Prism::ArrayNode)
      unknown = []
      names = args.flat_map do |argument|
        if argument.is_a?(Prism::DefNode)
          definition_context = context.dup
          definition_context.visibility = visibility unless class_method
          visit_def(argument, definition_context)
          next class_method ? [argument.name.to_s] : []
        end
        if literal_name?(argument)
          name = argument.unescaped.to_s
          record_declaration_dependency(node, target, name, node.name, singleton: class_method || target.singleton_scope)
          next [name]
        end

        visit(argument, context)
        result = argument.is_a?(Prism::CallNode) && ATTR_MACROS.include?(argument.name) ? accessor_names(argument).first : []
        unknown << argument if result.empty?
        result
      end
      names.uniq.each { |name| update_method_visibility(target, name, visibility, node, singleton: class_method) }
      record_unknown_visibility_result(node, target, unknown, visibility) if unknown.any?
      handled_call(arguments: false)
    end

    def accessor_names(call)
      macro = call.name
      args = arguments(call)
      if macro == :attr && args.size == 2 && (args.last.is_a?(Prism::TrueNode) || args.last.is_a?(Prism::FalseNode))
        macro = args.last.is_a?(Prism::TrueNode) ? :attr_accessor : :attr_reader
        args = args.take(1)
      end
      names = args.filter_map { |arg| literal_value(arg) if literal_name?(arg) }
      complete = names.length == args.length
      names = names.map { |name| "#{name}=" } if macro == :attr_writer
      names = names.flat_map { |name| [name, "#{name}="] } if macro == :attr_accessor
      [names, complete]
    end

    def record_unknown_visibility_result(node, context, arguments, visibility)
      operations = arguments.map { |arg| arg.respond_to?(:name) ? arg.name : arg.type }.map(&:to_s).uniq.sort
      record_semantic_blocker(
        :visibility_activation,
        node,
        context,
        "#{visibility} receives runtime-computed method names from #{operations.join(', ')}",
        receiver_kind: context.singleton_scope || node.name.to_s.end_with?('_class_method') ? :constant : :instance,
        suggested_action: :review_load_order
      )
    end

    def handle_module_function(node, context)
      return false unless node.name == :module_function
      return false unless context.owner

      args = arguments(node)
      if args.empty?
        context.module_function = true
        context.visibility = :private
        return handled_call
      end

      names = []
      unknown = []
      args.each do |argument|
        if argument.is_a?(Prism::DefNode)
          definition_context = context.dup
          definition_context.module_function = true
          definition_context.visibility = :private
          visit_def(argument, definition_context)
        else
          targets = declaration_names(argument, context)
          names.concat(targets)
          unknown << argument if targets.empty?
          visit(argument, context) unless literal_name?(argument)
        end
      end
      defer_module_functions(context, names, node) if names.any?
      record_unknown_visibility_result(node, context, unknown, :module_function) if unknown.any?
      handled_call(arguments: false)
    end

    def record_module_function_copy(node, context, instance_node)
      copy = add_module_function_definition(context, instance_node.name, node)
      module_function_sources[copy.graph_id] = [instance_node.graph_id]
      method_signatures[copy.graph_id] = method_signatures[instance_node.graph_id] if method_signatures[instance_node.graph_id]
    end

    def handle_alias_method(node, context)
      return false unless node.name == :alias_method
      return false unless record_alias_call(node, context, arguments(node))

      call_sites << build_call_site(node, context) if node.receiver
      handled_call
    end

    def declaration_names(argument, context)
      literal_name?(argument) ? [literal_value(argument)] : finite_argument_names(argument, context)
    end

    def record_alias_call(node, context, args)
      return false unless args.size == 2

      receivers = method_table_receivers(node, context)
      return false unless receivers.one? && receivers.first[:name]

      receiver = receivers.first
      target = context.dup
      target.owner = receiver[:name]
      target.singleton_scope = receiver[:kind] == :constant
      target.visibility = :public if target.owner != context.owner || target.singleton_scope != context.singleton_scope
      new_name, old_name = args.map do |argument|
        names = declaration_names(argument, context)
        names.first if names.one?
      end
      unless new_name && old_name
        record_dynamic_alias_target(target, node, old_name)
        return false
      end

      record_alias_method(target, node, new_name, old_name)
      true
    end

    def handle_method_removal(node, context)
      return false unless %i[remove_method undef_method].include?(node.name)

      owners, kind = method_change_scope(node, context)
      call_sites << build_call_site(node, context) if node.receiver || owners.empty?
      record_method_change(node, context, node.name, arguments(node), owners, kind)
      handled_call(block: true)
    end

    def record_reflected_method_changes(node, context, sites)
      sites.each do |site|
        next unless %w[remove_method undef_method alias_method module_function private protected public
                       private_class_method public_class_method].include?(site.message)

        args = arguments(node).drop(1)
        next if site.message == 'alias_method' && record_alias_call(node, context, args)

        owners, kind = method_change_scope(node, context)
        kind = :constant if site.message.end_with?('_class_method')
        args = args.drop(1) if site.message == 'alias_method'
        record_method_change(node, context, site.message.to_sym, args, owners, kind)
      end
    end

    def method_change_scope(node, context)
      tables = method_table_receivers(node, context)
      owners = tables.filter_map { |receiver| receiver[:name] }.uniq
      kinds = tables.map { |receiver| receiver[:singleton_class] ? :constant : receiver[:kind] }.uniq
      [owners, kinds.one? ? kinds.first : nil]
    end

    def record_method_change(node, context, operation, args, owners, kind)
      visibility = operation.to_s.delete_suffix('_class_method') if VISIBILITY_MACROS.include?(operation)
      return if args.empty? && (visibility || operation == :module_function)

      owners = Array(declaration_scope(owners.first)) if owners.one?
      args = args.first.elements if visibility && args.one? && args.first.is_a?(Prism::ArrayNode)
      names = args.map { |argument| declaration_names(argument, context) }
      if operation == :module_function && owners.one? && kind == :instance && names.none?(&:empty?)
        target = context.dup
        target.owner = owners.first
        return defer_module_functions(target, names.flatten.uniq, node)
      end
      if %i[alias_method module_function].include?(operation)
        names.flatten.uniq.each do |name|
          record_declaration_dependency(node, context, name, operation, singleton: kind == :constant,
                                                                        scope_owner: owners.empty? ? nil : owners)
        end
        return unless names.any?(&:empty?)

        return record_semantic_blocker(
          :declaration_dependency, node, context, "#{operation} target is not statically bounded",
          scope_owner: owners.empty? ? nil : owners, receiver_kind: kind, suggested_action: :make_method_name_literal
        )
      end
      if names.empty? || names.any?(&:empty?)
        record_semantic_blocker(
          visibility ? :visibility_activation : :dynamic_method_removal,
          node,
          context,
          "#{operation} target is not statically bounded",
          suggested_action: :make_method_name_literal,
          force_global: true
        )
      end

      if owners.one? && %i[instance constant].include?(kind) && %i[remove_method undef_method].include?(operation)
        table = kind == :constant ? :singleton_method : :instance_method
        names.each do |targets|
          record_method_lifecycle_event(context, node, operation, owners.first, table, targets.first) if targets.one?
        end
      end

      receiver = owners.empty? ? 'An unresolved receiver' : owners.join(', ')
      names.flatten.uniq.each do |name|
        details = { 'message' => name, 'owner_scope' => owners }
        details['visibility'] = visibility if visibility
        record_semantic_blocker(
          visibility ? :visibility_activation : operation, node, context,
          "#{receiver} calls #{operation} for #{name} with uncertain activation order",
          suggested_action: :review_method_activation,
          receiver_kind: kind,
          scope_owner: nil, details: details
        )
      end
    end

    def visit_alias_method_node(node, context)
      names = [node.new_name, node.old_name]
      return visit_children(node, context) unless names.all? { |name| literal_name?(name) || name.is_a?(Prism::InterpolatedSymbolNode) }

      new_name, old_name = names.map { |name| name.unescaped.to_s if literal_name?(name) }
      unless context.owner
        record_unowned_definition(node, context, new_name) if new_name
        record_dynamic_alias_target(context, node, old_name) if old_name
        return visit_children(node, context)
      end

      return record_alias_method(context, node, new_name, old_name) if new_name && old_name

      record_dynamic_alias_target(context, node, old_name)
      visit_children(node, context)
    end

    def record_unowned_definition(node, context, name)
      record_semantic_blocker(
        :dynamic_definition, node, context, 'Method definition has no statically known owner',
        receiver_kind: :implicit, details: { 'message' => name }
      )
    end

    def record_dynamic_alias_target(context, node, old_name)
      record_semantic_blocker(
        :dynamic_dispatch, node, context, 'An alias name is computed at runtime',
        receiver_kind: context.singleton_scope ? :constant : :instance,
        suggested_action: :make_method_name_literal,
        details: { 'message' => old_name, 'unbound_reference' => context.singleton_scope ? 'singleton_class' : 'instance' }
      )
      return unless context.singleton_scope && (old_name.nil? || old_name == 'new')
      return if physical_alias_source(context, node, 'new', :singleton_method, constructor: true)

      record_semantic_blocker(
        :dynamic_dispatch, node, context, 'A runtime-computed alias may invoke the initializer through Class#new',
        receiver_kind: :instance,
        suggested_action: :make_method_name_literal,
        details: { 'message' => 'initialize', 'unbound_reference' => 'instance', 'method_table_self' => 'singleton_method' }
      )
    end

    def record_alias_method(context, source_node, new_name, old_name)
      record_declaration_dependency(source_node, context, old_name, :alias, singleton: context.singleton_scope)
      kind = context.singleton_scope ? :singleton_method : :instance_method
      separator = kind == :singleton_method ? '.' : '#'
      id = "#{context.owner}#{separator}#{new_name}"
      constructor = kind == :singleton_method && %w[new allocate].include?(old_name)
      physical_source = physical_alias_source(context, source_node, old_name, kind, constructor: constructor)
      definition = add_definition(
        symbol_id: id,
        kind: kind,
        source_node: source_node,
        context: context,
        defined_via: :alias_method,
        owner: context.owner,
        name: new_name,
        visibility: physical_source&.visibility || context.visibility
      )
      method_signatures[definition.graph_id] = { 'complete' => false, 'conditional_definition' => true } unless context.static_declaration?
      metadata = { 'original_message' => old_name, 'alias_method' => true }
      metadata['physical_target_definition_id'] = physical_source.graph_id if physical_source
      metadata['constructor_alias'] = true if constructor && !physical_source
      add_scanned_call_site(
        source_node: source_node,
        context: context,
        role: :alias_target,
        caller_id: definition.graph_id,
        message: old_name,
        receiver_kind: :self,
        receiver_name: context.owner,
        dynamic: false,
        metadata: metadata
      )
      return unless constructor && old_name == 'new'

      initialize_metadata = {
        'original_message' => 'new', 'implicit_from' => 'new', 'implicit_private_dispatch' => true, 'constructor_alias' => true
      }
      initialize_metadata['captured_constructor_definition_id'] = physical_source.graph_id if physical_source
      add_scanned_call_site(
        source_node: source_node,
        context: context,
        role: :initialize,
        caller_id: definition.graph_id,
        message: 'initialize',
        receiver_kind: :instance,
        receiver_name: context.owner,
        metadata: initialize_metadata
      )
    end

    def declaration_scope(owner)
      fact = constant_facts[owner]
      return owner unless fact
      return unless fact.exact

      fact.exact_class_object? ? fact.values : owner
    end

    def record_declaration_dependency(node, context, name, operation, singleton:, scope_owner: declaration_scope(context.owner))
      record_semantic_blocker(
        :declaration_dependency, node, context,
        "#{operation} at #{context.relative_file}:#{node.location.start_line} needs #{name} when the file loads",
        receiver_kind: singleton ? :constant : :instance, scope_owner: scope_owner, suggested_action: :review_method_activation,
        details: { 'message' => name, 'operation' => operation.to_s }
      )
    end

    def physical_alias_source(context, source_node, old_name, kind, constructor:)
      return unless context.static_ancestry || constructor

      nodes.reverse_each.find do |definition|
        definition.kind == kind && definition.owner == context.owner && definition.name == old_name &&
          definition.file == context.relative_file && definition.line <= source_node.location.start_line
      end
    end
  end
end
