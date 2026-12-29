# frozen_string_literal: true

module Necropsy
  class AstScanner
    private

    def visit_constant_write(node, context)
      return visit_children(node, context) unless struct_or_data_definition?(node.value)

      owner = qualify_constant(node.name.to_s, context.namespace)
      data = class_record(owner)
      data[:kind] = :class
      data[:file] = context.relative_file
      data[:line] = node.location.start_line
      instantiated_classes << owner

      value_arguments = arguments(node.value)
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

      block = node.value.block
      if block.is_a?(Prism::BlockArgumentNode)
        record_semantic_blocker(
          :dynamic_generated_methods,
          node.value,
          context,
          "#{node.value.name} class body is supplied at runtime",
          suggested_action: :review_generated_methods,
          scope_owner: owner
        )
        return visit(block, context)
      end
      return unless block.is_a?(Prism::BlockNode)

      block_context = context.dup
      block_context.namespace = owner
      block_context.owner = owner
      block_context.singleton_scope = false
      block_context.visibility = :public
      block_context.module_function = false
      block_context.static_ancestry = false
      visit(block.body, block_context)
    end

    def struct_or_data_definition?(value)
      return false unless value.is_a?(Prism::CallNode)

      receiver_name = constant_name(value.receiver)
      (receiver_name == 'Struct' && value.name == :new) || (receiver_name == 'Data' && value.name == :define)
    end

    def visit_children(node, context)
      node.child_nodes.compact.each { |child| visit(child, context) }
    end
  end
end
