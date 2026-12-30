# frozen_string_literal: true

module Necropsy
  class AstScanner
    private

    def visit_constant_write(node, context)
      return visit_children(node, context) unless node.value.is_a?(Prism::CallNode) && %i[new define].include?(node.value.name)

      owner = if node.is_a?(Prism::ConstantPathWriteNode)
                constant_write_name(node.target, context.lexical_nesting)
              else
                qualify_constant(node.name.to_s, context.namespace)
              end
      return visit_children(node, context) unless owner

      kind = @namespace_factories[[context.file, node.value.location.start_offset]]
      if !kind && class_data.key?(owner) && namespace_factory_receiver(node.value)
        record_semantic_blocker(
          :dynamic_ancestry, node.value, context, "#{owner} can refer to more than one class or module",
          scope_owner: owner, suggested_action: :make_superclass_static
        )
      end
      return visit_children(node, context) unless kind || struct_or_data_definition?(node.value, context.lexical_nesting)

      factory = build_call_site(node.value, context)
      record_instantiation(node.value, context, factory) if kind
      call_sites << factory.with(metadata: factory.metadata.merge('value_factory' => true))
      arguments(node.value).each { |argument| visit(argument, context) }
      if kind
        record_class_info(node, owner, context, kind: kind, superclass: arguments(node.value).first)
      else
        record_value_members(node, owner, context)
      end
      visit_value_block(node.value, owner, context, namespace_factory: kind)
    end

    def record_value_members(node, owner, context)
      data = class_record(owner)
      data[:kind] = :class
      data[:file] = context.relative_file
      data[:line] = node.location.start_line
      instantiated_classes << owner

      value_arguments = member_arguments(node.value)
      names = value_arguments.filter_map { |argument| literal_value(argument) if literal_name?(argument) }
      if names.length != value_arguments.length
        record_semantic_blocker(
          :dynamic_generated_methods,
          node.value,
          context,
          "#{node.value.name} has runtime-computed member names",
          suggested_action: :make_member_name_literal,
          scope_owner: owner
        )
      end

      names.each do |name|
        add_definition(
          symbol_id: "#{owner}##{name}",
          kind: :instance_method,
          source_node: node,
          context: context,
          defined_via: node.value.name == :define ? :data_define : :struct_new,
          owner: owner,
          name: name,
          visibility: :public
        )
        next if node.value.name == :define

        add_definition(
          symbol_id: "#{owner}##{name}=",
          kind: :instance_method,
          source_node: node,
          context: context,
          defined_via: :struct_new,
          owner: owner,
          name: "#{name}=",
          visibility: :public
        )
      end
    end

    def namespace_factory_receiver(value)
      return unless value.is_a?(Prism::CallNode) && value.name == :new

      name = constant_name(value.receiver)
      name if %w[Class ::Class Module ::Module].include?(name)
    end

    def pending_namespace_factory?(assignments)
      assignments&.one? && namespace_factory_receiver(assignments.first.first)
    end

    def resolve_namespace_factory_overrides
      @namespace_factory_overrides = @namespace_factory_overrides.each_with_object({}) do |(name, nesting, singleton, path, offset), owners|
        if nesting
          candidates = constant_candidates(name, nesting)
          name = known_constant_key(candidates) || candidates.last
        end
        (owners[[name, singleton]] ||= []) << [path, offset]
      end
    end

    def resolve_factory_alias(name, fact)
      return if @namespace_factory_overrides.empty?

      target = constant_namespace(fact)
      return if target == name || !%w[Class Module].include?(target)

      [false, true].each do |singleton|
        overrides = @namespace_factory_overrides[[name, singleton]]
        (@namespace_factory_overrides[[target, singleton]] ||= []).concat(overrides) if overrides
      end
    end

    def namespace_factory_overridden?(owner, expression, file)
      return false if @namespace_factory_overrides.empty?

      earlier_declaration?(@namespace_factory_overrides[[owner, true]], expression, file) ||
        earlier_declaration?(@namespace_factory_overrides[['Class', false]], expression, file)
    end

    def earlier_declaration?(declarations, expression, file)
      declarations&.any? do |path, offset|
        path == file ? offset < expression.location.start_offset : !project.test_file?(path) || project.test_file?(file)
      end
    end

    def index_namespace_factory(name, call, nesting, file)
      receiver = namespace_factory_receiver(call)
      return unless receiver

      namespace, _, leaf = name.rpartition('::')
      return if @unresolved_constant_writes.include?(leaf) || (!namespace.empty? && !class_data.key?(namespace))
      return if earlier_declaration?(class_data.dig(name, :declarations), call, file)

      owner = receiver.delete_prefix('::')
      return unless constant_namespace(constant_fact_for(receiver, nesting)) == owner
      return if namespace_factory_overridden?(owner, call, file)

      args = arguments(call)
      return if owner == 'Module' ? !args.empty? : args.size > 1

      data = class_record(name)
      data[:kind] = @namespace_factories[[file, call.location.start_offset]] = owner == 'Module' ? :module : :class
      if owner == 'Class'
        candidates = superclass_candidates(args.first, name, nesting)
        data[:superclass_candidates] = candidates
        @uncertain_constant_ancestry << name if args.first && candidates.empty?
      end
      true
    end

    def visit_value_block(call, owner, context, namespace_factory:)
      block = call.block
      if block.is_a?(Prism::BlockArgumentNode)
        record_semantic_blocker(
          :dynamic_generated_methods,
          call,
          context,
          "#{call.name} class body is supplied at runtime",
          suggested_action: :review_generated_methods,
          scope_owner: owner
        )
        return visit(block, context)
      end
      return unless block.is_a?(Prism::BlockNode)

      # Class.new and Module.new change self while retaining the block's lexical constant scope.
      block_context = context.dup
      block_context.namespace = owner unless namespace_factory
      block_context.owner = owner
      block_context.singleton_scope = false
      block_context.visibility = :public
      block_context.module_function = false
      block_context.static_ancestry = false unless namespace_factory
      visit(block.parameters, block_context)
      visit(block.body, block_context)
    end

    def member_arguments(call)
      args = arguments(call)
      return args unless call.name == :new

      args = args.drop(1) if args.first.is_a?(Prism::StringNode) || args.first.is_a?(Prism::NilNode)
      args.last.is_a?(Prism::KeywordHashNode) ? args.take(args.length - 1) : args
    end

    def struct_or_data_definition?(value, nesting)
      return false unless value.is_a?(Prism::CallNode)

      expected = case value.name
                 when :new then 'Struct'
                 when :define then 'Data'
                 else return false
                 end

      name = constant_name(value.receiver)
      return true if name == "::#{expected}"
      return false unless name == expected

      key = known_constant_key(constant_candidates(name, nesting))
      !key || constant_namespace(fact_for_constant_key(key)) == expected
    end

    def visit_children(node, context)
      node.child_nodes.compact.each { |child| visit(child, context) }
    end
  end
end
