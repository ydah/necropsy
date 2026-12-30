# frozen_string_literal: true

module Necropsy
  class AstScanner
    RESPOND_TO_TRUTHY_LITERAL_TYPES = %i[
      array_node float_node hash_node imaginary_node integer_node
      interpolated_match_last_line_node interpolated_regular_expression_node
      interpolated_string_node interpolated_symbol_node interpolated_x_string_node
      keyword_hash_node match_last_line_node range_node rational_node
      regular_expression_node source_encoding_node source_file_node source_line_node
      string_node symbol_node true_node x_string_node
    ].freeze

    private

    def callback_names(node)
      names = symbol_arguments(node)
      with = keyword_value(node, 'with')
      names << with if with.is_a?(String)
      names.uniq
    end

    def custom_validator_names(node)
      keyword_keys(node).reject { |name| RAILS_BUILTIN_VALIDATORS.include?(name) }.map do |name|
        name.split('_').map(&:capitalize).join
      end
    end

    def delegated_method_name(name, target, prefix)
      return name unless prefix

      prefix_name = prefix == true ? target.to_s.delete_prefix('@') : prefix.to_s
      "#{prefix_name}_#{name}"
    end

    def record_delegate_target(caller_id, target, node, context)
      record_reference_call(
        caller_id, target.to_s.delete_prefix('@'), node, context,
        role: :delegate_target, receiver_kind: :self
      )
    end

    def record_delegated_message(caller_id, message, node, context)
      record_reference_call(caller_id, message, node, context, role: :delegate_message, receiver_kind: :unknown)
    end

    def record_symbol_reference(node, context)
      visibilities = METHOD_PRESENCE_QUERIES[node.name]
      return unless visibilities || SYMBOL_REFERENCE_CALLS.include?(node.name)
      return if arguments(node).empty?

      literal = literal_argument(node, index: 0)
      messages = literal ? [literal] : finite_message_names(node, context)
      if visibilities
        return each_method_table(method_table_receivers(node, context)) do |group|
          record_method_presence(node, context, group, messages, visibilities)
        end
      end

      return record_dynamic_dispatch(node, context) if messages.empty? && %i[method public_method].include?(node.name)

      unbound = %i[instance_method public_instance_method].include?(node.name)
      return if messages.empty? && !unbound

      receivers = unbound ? method_table_receivers(node, context) : [classify_receiver(node.receiver, context)]
      if unbound && (messages.empty? || receivers.first[:method_table_self])
        each_method_table(receivers) { |group| record_dynamic_unbound_reference(node, context, group, messages) }
      end

      messages.product(receivers) do |message, receiver|
        metadata = symbol_reference_metadata(node)
        if unbound
          singleton = receiver[:kind] == :constant || receiver[:singleton_class]
          metadata['unbound_reference'] = singleton ? 'singleton_class' : 'instance'
        end
        record_reference_call(
          context.current_caller_id, message, node, context,
          role: :symbol_reference,
          receiver_kind: receiver[:kind],
          receiver_name: receiver[:name],
          candidates: receiver[:candidates],
          metadata: metadata
        )
      end
    end

    def each_method_table(receivers, &)
      receivers.group_by { |receiver| [receiver[:kind], receiver[:singleton_class]] }.each_value(&)
    end

    def method_table_receivers(node, context)
      fact = context.flow_result&.fact_for(node.receiver)
      if fact&.kind == :method_table_set
        return [{ kind: :unknown, candidates: [] }, { kind: :unknown, candidates: [], singleton_class: true }] unless fact.exact

        return fact.summary.fetch('tables').map do |kind, owner|
          { kind: kind.to_sym, name: owner, candidates: [owner] }
        end
      end
      if fact&.exact && %i[class_object singleton_class].include?(fact.kind) && fact.values.any?
        kind = fact.kind == :singleton_class ? :constant : :instance
        return fact.values.map { |owner| { kind: kind, name: owner, candidates: [owner] } }
      end

      if node.receiver.is_a?(Prism::CallNode) && node.receiver.name == :singleton_class
        receiver = classify_receiver(node.receiver.receiver, context)
        return [self_method_table_receiver(receiver, context, singleton: true)] if %i[implicit self].include?(receiver[:kind])

        return [receiver.merge(singleton_class: true)]
      end
      return [{ kind: :unknown, candidates: [], singleton_class: true }] if fact&.kind == :singleton_class

      receiver = classify_receiver(node.receiver, context)
      case receiver[:kind]
      when :constant
        [receiver.merge(kind: :instance)]
      when :implicit, :self
        [self_method_table_receiver(receiver, context, singleton: context.singleton_scope)]
      else
        [receiver]
      end
    end

    def self_method_table_receiver(receiver, context, singleton:)
      caller_kind = context.current_kind
      kind = singleton && caller_kind != :instance_method ? :constant : :instance
      receiver = receiver.merge(kind: kind)
      return receiver unless %i[singleton_method instance_method].include?(caller_kind)

      receiver.merge(method_table_self: singleton && caller_kind == :instance_method ? 'instance_singleton_class' : caller_kind.to_s)
    end

    def record_method_presence(node, context, receivers, messages, visibilities)
      owners = receivers.flat_map { |receiver| receiver.fetch(:candidates) }
      return record_uncertainty_at(node, context) if owners.empty? && messages.empty?

      receiver = receivers.first
      receiver_kind = receiver[:singleton_class] && receiver[:kind] == :unknown ? :constant : receiver.fetch(:kind)
      inherit = !%i[false_node nil_node].include?(arguments(node)[1]&.type)
      reason = "#{node.name} checks whether a method is defined#{' locally' unless inherit}"
      (messages.empty? ? [nil] : messages).each do |message|
        record_semantic_blocker(
          :method_presence, node, context, reason,
          scope_owner: owners.empty? ? nil : owners, receiver_kind: receiver_kind,
          details: {
            'message' => message, 'visibilities' => visibilities, 'inherit' => inherit, 'method_table_self' => receiver[:method_table_self]
          }
        )
      end
    end

    def method_name_guard(node)
      enumeration = node.receiver
      return unless %i[select filter find_all each].include?(node.name) && arguments(node).empty?
      return unless enumeration.is_a?(Prism::CallNode) && enumeration.name == :public_instance_methods
      return if enumeration.receiver || enumeration.block || arguments(enumeration).any?

      block = node.block
      return unless block.parameters.is_a?(Prism::BlockParametersNode)

      parameters = block.parameters.parameters
      parameter = parameters&.requireds&.first
      return unless parameter.is_a?(Prism::RequiredParameterNode) && parameters.compact_child_nodes.one?
      return unless block.body.is_a?(Prism::StatementsNode) && block.body.body.one?

      condition = block.body.body.first
      return unless condition.is_a?(Prism::AndNode)

      test = condition.left
      return unless test.is_a?(Prism::CallNode) && test.name == :start_with? && !test.block
      return unless test.receiver.is_a?(Prism::LocalVariableReadNode) && test.receiver.name == parameter.name

      lookup = immediate_unbound_lookup(condition.right, parameter.name)
      return unless lookup

      prefixes = arguments(test)
      return unless prefixes.length.between?(1, FlowInterpreter::MAX_ATOMS)
      return unless prefixes.all? { |arg| arg.is_a?(Prism::StringNode) && arg.unescaped.ascii_only? && !arg.unescaped.empty? }

      { lookup => prefixes.map(&:unescaped) }.compare_by_identity
    end

    def immediate_unbound_lookup(lookup, name)
      lookup = lookup.receiver while lookup.is_a?(Prism::CallNode) && lookup.receiver.is_a?(Prism::CallNode)
      return unless lookup.is_a?(Prism::CallNode) && !lookup.receiver && %i[instance_method public_instance_method].include?(lookup.name)

      args = arguments(lookup)
      lookup if args.one? && args.first.is_a?(Prism::LocalVariableReadNode) && args.first.name == name
    end

    def record_dynamic_unbound_reference(node, context, receivers, messages)
      owners = receivers.flat_map { |receiver| receiver.fetch(:candidates) }
      return record_uncertainty_at(node, context) if owners.empty?

      receiver = receivers.first
      reason = messages.empty? ? 'Unbound method name is computed at runtime' : 'Unbound lookup can use a different method table'
      (messages.empty? ? [nil] : messages).each do |message|
        details = { 'message' => message, 'method_table_self' => receiver[:method_table_self] }
        prefixes = context.method_name_guard&.[](node)
        details['method_name_prefixes'] = prefixes if prefixes
        record_semantic_blocker(
          :dynamic_unbound_method, node, context, reason,
          scope_owner: owners, receiver_kind: receiver.fetch(:kind), suggested_action: :review_receiver_flow,
          details: details
        )
      end
    end

    def record_symbol_to_proc(node, context)
      block = node.block
      return unless block.is_a?(Prism::BlockArgumentNode)

      names = symbol_block_names(block.expression, context)
      return if names.empty?

      instantiated_classes << 'Symbol'
      emit_syntax_call(block.expression, context, 'to_proc', 'block_argument', :instance, ['Symbol'], nil)

      names.each do |name|
        record_reference_call(
          context.current_caller_id, name, node, context, role: :symbol_to_proc, receiver_kind: :unknown
        )
      end
    end

    def symbol_block_names(expression, context)
      return [expression.unescaped.to_s] if expression.is_a?(Prism::SymbolNode)

      fact = context.flow_result&.fact_for(expression)
      fact&.exact && fact.kind == :symbol_set ? fact.values : []
    end

    def record_reference_call(caller_id, message, node, context, role:, receiver_kind:, receiver_name: nil,
                              candidates: [], metadata: {})
      add_scanned_call_site(
        source_node: node,
        context: context,
        role: role,
        caller_id: caller_id,
        message: message.to_s,
        receiver_kind: receiver_kind,
        receiver_name: receiver_name,
        dynamic: false,
        metadata: { 'symbol_reference' => true, 'receiver_candidates' => Array(candidates) }.merge(metadata)
      )
    end

    def symbol_reference_metadata(node)
      metadata = { 'original_message' => node.name.to_s }
      return metadata unless node.name == :respond_to?

      metadata['include_private'] = respond_to_include_private(arguments(node))
      metadata
    end

    def respond_to_include_private(call_arguments)
      return false unless call_arguments.length > 1

      argument = call_arguments[1]
      return false if %i[false_node nil_node].include?(argument.type)
      return true if RESPOND_TO_TRUTHY_LITERAL_TYPES.include?(argument.type)

      'unknown'
    end
  end
end
