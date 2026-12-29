# frozen_string_literal: true

module Necropsy
  module EntryPoints
    module BlockParameter
      module_function

      def name(block)
        return unless block.is_a?(Prism::BlockNode)

        parameters = block.parameters
        case parameters&.type
        when :numbered_parameters_node then :_1
        when :it_parameters_node then :it
        when :block_parameters_node
          parameters = parameters.parameters
          return unless parameters

          # These DSLs yield one argument, so a post parameter takes precedence over an optional one.
          parameter = parameters.requireds.first || parameters.posts.first || parameters.optionals.first
          parameter.name if parameter.respond_to?(:name)
        end
      end

      def each_call(block, name)
        return unless block.body

        implicit_it = block.parameters.type == :it_parameters_node
        pending = [[block.body, 0]]
        until pending.empty?
          node, depth = pending.pop
          case node
          when Prism::CallNode
            yield node if receiver?(node.receiver, name, depth, implicit_it)
          when Prism::BlockNode, Prism::LambdaNode
            depth += 1
          when Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode, Prism::DefNode
            next
          end
          node.compact_child_nodes.reverse_each { |child| pending << [child, depth] }
        end
      end

      def receiver?(node, name, depth, implicit_it)
        return node&.type == :it_local_variable_read_node && depth.zero? if implicit_it

        node.is_a?(Prism::LocalVariableReadNode) && node.name == name && node.depth == depth
      end
      private_class_method :receiver?
    end
  end
end
