# frozen_string_literal: true

module Necropsy
  class AstScanner
    # Owns framework and Ruby DSL semantics while the scanner coordinates
    # traversal and state. The scanner is passed as a narrow context so the
    # existing graph-building behavior remains unchanged.
    class DslRules
      NODE_PATTERN_MACRO_OWNERS = %w[RuboCop::NodePattern::Macros RuboCop::AST::NodePattern::Macros].freeze

      # shortcut: extracts helper tokens without validating the pattern, use a parser if validation is needed
      NODE_PATTERN_HELPER_TOKENS = %r{
        ".*?" | /(?:\\/|[^/])*(?<!\\)/[imxo]* | :[\w+@*/?!<>=~|%^&-]+ |
        \#(?:([A-Z:][a-zA-Z_:]+)\.)?([a-z][a-zA-Z0-9_]*[!?]?) |
        \#[^\n]*
      }x
      NODE_PATTERN_RECEIVER = /\A(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*\z/
      private_constant :NODE_PATTERN_MACRO_OWNERS, :NODE_PATTERN_HELPER_TOKENS, :NODE_PATTERN_RECEIVER

      def initialize(scanner)
        @scanner = scanner
      end

      %i[
        accessor_names accessor_override add_definition add_generated_methods add_scanned_call_site arguments callback_names class_record
        ancestry_candidates constant_candidates constant_fact_for constant_name
        convention_ancestors custom_validator_names defer_lifecycle_callbacks definition_macro_override delegated_method_name handled_call
        keyword_keys keyword_value known_constant_key
        literal_argument literal_name? literal_value method_kind_and_separator project record_delegate_target
        record_delegated_message record_method_lifecycle_relation
        entrypoint_hints record_semantic_blocker symbol_arguments visit visit_synthetic_body
      ].each do |method_name|
        define_method(method_name) do |*args, **kwargs, &block|
          @scanner.send(method_name, *args, **kwargs, &block)
        end
      end

      private

      def handle_module_relation(node, context)
        return unless MODULE_RELATION_MACROS.include?(node.name)

        owner, singleton_scope, local = macro_receiver(node, context)
        class_receiver = !singleton_scope && (!local || context.current_kind != :instance_method)
        override = definition_macro_override(context, node.name, owner) if owner && class_receiver
        forwarded = override&.fetch(:groups)
        return if forwarded && forwarded.empty?

        defer_lifecycle_callbacks(node.name, node, context, arguments(node)) unless forwarded
        return unless owner || context.owner

        unless owner && context.static_ancestry && !override&.dig(:conditional)
          owner ||= context.owner
          constants = if forwarded
                        forwarded.flat_map { |group| known_constant_key(group) || group }
                      else
                        arguments(node).filter_map { |argument| constant_name(argument) }
                      end
          class_record(owner)[:dynamic] = true
          record_semantic_blocker(
            :dynamic_ancestry,
            node,
            context,
            "#{node.name} is not an unconditional load-time ancestry mutation",
            suggested_action: :make_ancestry_static,
            scope_owner: [owner, *constants].uniq,
            force_global: %w[BasicObject Kernel Object].include?(owner)
          )
          return
        end

        data = class_record(owner)
        key = module_relation_key(node.name, singleton_scope)
        if forwarded
          forwarded.each { |group| record_module_relation(data, key, group.dup, node.name, context) }
          return
        end
        if context.owner && node.name == :extend && arguments(node).any?(Prism::SelfNode)
          record_module_relation(data, key, [context.owner], node.name, context)
        end

        dynamic_arguments = arguments(node).reject do |argument|
          constant_name(argument) || (node.name == :extend && argument.is_a?(Prism::SelfNode))
        end
        unless dynamic_arguments.empty?
          data[:dynamic] = true
          record_semantic_blocker(
            :dynamic_ancestry,
            node,
            context,
            "#{node.name} has a runtime-computed module and lookup cannot be closed",
            suggested_action: :make_ancestry_static,
            scope_owner: owner
          )
        end

        arguments(node).reverse_each do |argument|
          candidates = ancestry_candidates(argument, context.lexical_nesting, context.flow_result)
          record_module_relation(data, key, candidates, node.name, context) unless candidates.empty?
        end
      end

      def record_module_relation(data, key, group, name, context)
        data[key] << group
        record_method_lifecycle_relation(group, context)
        (data[:test_module_relations] ||= {}.compare_by_identity)[group] = true if context.test
        data[:extends] << group if name == :extend
      end

      def macro_receiver(node, context)
        return [context.owner, context.singleton_scope, true] if !node.receiver || node.receiver.is_a?(Prism::SelfNode)

        fact = context.flow_result&.fact_for(node.receiver)
        return unless fact&.exact && fact.values.one?
        return [fact.values.first, false, false] if fact.exact_class_object?

        [fact.values.first, true, false] if fact.kind == :singleton_class && node.name != :extend
      end

      def module_relation_key(name, singleton_scope)
        return :singleton_includes if singleton_scope && name == :include
        return :singleton_prepends if singleton_scope && name == :prepend
        return :singleton_includes if name == :extend

        :"#{name}s"
      end

      def handle_rails_callback(node, context)
        return false unless context.owner
        return false if context.test

        if runtime_block_macro_enabled?(node)
          callback = keyword_value(node, 'callback')
          if callback.is_a?(String)
            entrypoint_hints << EntryPoint.new(
              node_id: "#{context.owner}##{callback}", reason: :callback_registered,
              evidence: { 'type' => 'runtime_callback', 'macro' => node.name.to_s }
            )
          elsif keyword_keys(node).include?('callback')
            record_semantic_blocker(
              :framework_runtime_callback,
              node,
              context,
              "#{node.name} callback is not statically bounded",
              suggested_action: :review_callback
            )
          end
          return register_callback_block(node, context, :runtime_callback_block)
        end

        if RAILS_CALLBACK_MACROS.include?(node.name)
          return false if callback_disabled?(node)

          record_callback_condition_blocker(node, context) if callback_condition_unknown?(node)
          callback_names(node).each do |method_name|
            entrypoint_hints << EntryPoint.new(node_id: "#{context.owner}##{method_name}", reason: :callback_registered)
          end
          callback_condition_names(node).each do |method_name|
            entrypoint_hints << EntryPoint.new(
              node_id: "#{context.owner}##{method_name}",
              reason: :callback_registered,
              evidence: { 'type' => 'callback_condition', 'macro' => node.name.to_s }
            )
          end
          return register_callback_block(node, context, :callback_block)
        elsif node.name == :validates
          custom_validator_names(node).each do |validator|
            constant_candidates("#{validator}Validator", context.lexical_nesting).each do |owner|
              entrypoint_hints << EntryPoint.new(node_id: "#{owner}#validate_each", reason: :callback_registered)
            end
          end
        elsif node.name == :validates_with
          arguments(node).filter_map { |argument| constant_name(argument) }.each do |validator|
            constant_candidates(validator, context.lexical_nesting).each do |owner|
              entrypoint_hints << EntryPoint.new(node_id: "#{owner}#validate", reason: :callback_registered)
            end
          end
        end
        false
      end

      def register_callback_block(node, context, purpose)
        block = node.block
        if block.is_a?(Prism::BlockArgumentNode)
          record_semantic_blocker(
            :framework_runtime_callback,
            node,
            context,
            "#{node.name} block is supplied at runtime",
            suggested_action: :review_callback
          )
          return false
        end
        return false unless block.is_a?(Prism::BlockNode)

        synthetic = visit_synthetic_body(block.body, context, purpose)
        return true unless synthetic

        entrypoint_hints << EntryPoint.new(
          node_id: synthetic.graph_id,
          reason: :callback_registered,
          evidence: { 'type' => purpose.to_s, 'macro' => node.name.to_s }
        )
        true
      end

      def runtime_block_macro_enabled?(node)
        return framework_enabled?('rails') if RAILS_RUNTIME_BLOCK_MACROS.include?(node.name)
        return framework_enabled?('sidekiq') if SIDEKIQ_RUNTIME_BLOCK_MACROS.include?(node.name)

        false
      end

      def handle_graphql_field(node, context)
        return unless node.name == :field && context.owner && !context.test
        return unless framework_enabled?('graphql')
        return unless graphql_owner?(context.owner)

        method_name = if keyword_keys(node).include?('method')
                        keyword_value(node, 'method')
                      else
                        literal_argument(node, index: 0)
                      end
        if method_name.is_a?(String)
          entrypoint_hints << EntryPoint.new(
            node_id: "#{context.owner}##{method_name}",
            reason: :graphql_field,
            evidence: { 'type' => 'graphql_field', 'field' => literal_argument(node, index: 0) }
          )
        else
          record_semantic_blocker(
            :graphql_field,
            node,
            context,
            'GraphQL field resolver method is not statically bounded',
            suggested_action: :review_graphql_field
          )
        end
      end

      def graphql_owner?(owner)
        owner.end_with?('Type', 'Resolver', 'Mutation', 'Subscription') ||
          convention_ancestors(owner).any? { |ancestor| ancestor.start_with?('GraphQL::') }
      end

      def framework_enabled?(name)
        project.frameworks.include?(name)
      end

      def callback_condition_names(node)
        %w[if unless].filter_map do |key|
          value = keyword_value(node, key)
          value if value.is_a?(String)
        end.uniq
      end

      def callback_disabled?(node)
        (keyword_keys(node).include?('if') && keyword_value(node, 'if') == false) ||
          (keyword_keys(node).include?('unless') && keyword_value(node, 'unless') == true)
      end

      def callback_condition_unknown?(node)
        keyword_keys(node).intersect?(%w[if unless]) &&
          keyword_value(node, 'if').nil? && keyword_value(node, 'unless').nil?
      end

      def record_callback_condition_blocker(node, context)
        record_semantic_blocker(
          :rails_callback_condition,
          node,
          context,
          'callback condition is not statically known',
          suggested_action: :review_callback_condition
        )
      end

      def handle_node_pattern(node, context)
        return false unless context.owner && !context.singleton_scope && context.current_caller_id == context.root_id
        return false unless node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)
        return false if definition_macro_override(context, node.name)

        args = arguments(node)
        return false unless args.length == 2 || (args.length == 3 && args.last.is_a?(Prism::KeywordHashNode))
        return false if args[1].is_a?(Prism::KeywordHashNode)
        return false unless node_pattern_owner?(context.owner)

        name = literal_argument(node, index: 0)
        if name && !name.empty? && name.valid_encoding?
          definition = add_generated_methods(context, [name], node, defined_via: node.name).first
          record_node_pattern_calls(args[1], context, definition)
        else
          record_semantic_blocker(
            :dynamic_generated_methods, node, context, "#{node.name} has a runtime-computed method name",
            suggested_action: :make_method_name_literal
          )
        end
        handled_call
      end

      def record_node_pattern_calls(pattern, context, definition)
        matcher_context = context.dup
        matcher_context.current_caller_id = definition.graph_id
        matcher_context.current_kind = definition.kind
        unless pattern.is_a?(Prism::StringNode) && pattern.unescaped.valid_encoding?
          record_semantic_blocker(
            :dynamic_dispatch, pattern, matcher_context, 'NodePattern helper names are computed at runtime',
            receiver_kind: :implicit, suggested_action: :make_pattern_literal,
            details: { 'method_table_self' => 'instance_singleton_class' }
          )
          return
        end

        seen = Set.new
        nesting = [context.owner]
        pattern.unescaped.scan(NODE_PATTERN_HELPER_TOKENS) do |receiver, message|
          next unless message && seen.add?([receiver, message])

          candidates = nesting
          if receiver
            next unless NODE_PATTERN_RECEIVER.match?(receiver)

            # RuboCop compiles the method with string class_eval in the declaring owner.
            fact = constant_fact_for(receiver, nesting)
            next unless fact.exact_class_object? && known_constant_key(fact.values)

            candidates = fact.values
          end
          add_scanned_call_site(
            source_node: pattern, context: matcher_context, role: :call,
            message: message, receiver_kind: receiver ? :constant : :implicit, receiver_name: candidates.first,
            metadata: { 'original_message' => message, 'receiver_candidates' => candidates }
          )
        end
      end

      def node_pattern_owner?(owner)
        convention_ancestors(owner).intersect?(%w[RuboCop::Cop::Base RuboCop::Cop::Cop]) ||
          class_record(owner)[:extends].any? do |names|
            resolved = names.find { |name| NODE_PATTERN_MACRO_OWNERS.include?(name) || known_constant_key([name]) }
            NODE_PATTERN_MACRO_OWNERS.include?(resolved)
          end
      end

      def handle_generated_methods(node, context)
        return handle_node_pattern(node, context) if NODE_PATTERN_MACROS.include?(node.name)
        return false unless RAILS_GENERATED_METHOD_MACROS.include?(node.name)
        return false unless context.owner && !context.test && rails_framework_enabled?

        return handle_rails_enum(node, context) if node.name == :enum
        return handle_rails_scope(node, context) if node.name == :scope

        names = literal_positional_names(node)
        if names.empty?
          record_semantic_blocker(
            :rails_generated_methods,
            node,
            context,
            "#{node.name} has dynamic generated method names",
            suggested_action: :review_generated_methods
          )
          return handled_call
        end

        case node.name
        when :store_accessor
          add_generated_methods(context, names.drop(1).flat_map { |name| [name, "#{name}="] }, node)
        when :store
          accessors = array_keyword_values(node, 'accessors')
          add_generated_methods(context, [names.first, "#{names.first}=", *accessors.flat_map { |name| [name, "#{name}="] }], node)
        when :attribute
          add_generated_methods(context, [names.first, "#{names.first}="], node)
        when :class_attribute, :mattr_reader, :mattr_writer, :mattr_accessor,
             :cattr_reader, :cattr_writer, :cattr_accessor
          reader = !node.name.to_s.end_with?('_writer')
          writer = !node.name.to_s.end_with?('_reader')
          generated = names.flat_map { |name| [reader && name, writer && "#{name}="].compact }
          add_generated_methods(context, generated, node)
          add_generated_methods(context, generated, node, kind: :singleton_method)
        when :belongs_to, :has_one
          names.each do |name|
            add_generated_methods(
              context,
              [name, "#{name}=", "build_#{name}", "create_#{name}", "create_#{name}!", "reload_#{name}", "reset_#{name}"],
              node
            )
          end
        when :has_many
          names.each { |name| add_generated_methods(context, [name, "#{name}="], node) }
        end
        handled_call
      end

      def handle_rails_enum(node, context)
        declarations = enum_declarations(node)
        if declarations.empty?
          record_semantic_blocker(
            :rails_generated_methods,
            node,
            context,
            'enum has a dynamic name or value set',
            suggested_action: :review_generated_methods
          )
          return handled_call
        end

        declarations.each do |enum_name, values|
          add_generated_methods(context, [enum_name, "#{enum_name}="], node)
          next if keyword_value(node, 'instance_methods') == false

          decorated = values.map { |value| decorate_enum_value(enum_name, value, node) }
          add_generated_methods(context, decorated.flat_map { |value| ["#{value}?", "#{value}!"] }, node)
          next if keyword_value(node, 'scopes') == false

          scopes = decorated.flat_map { |value| [value, "not_#{value}"] }
          add_generated_methods(context, scopes, node, kind: :singleton_method)
        end
        handled_call
      end

      def enum_declarations(node)
        positional = arguments(node).grep_v(Prism::KeywordHashNode)
        if literal_name?(positional.first)
          values = literal_hash_keys(positional[1])
          values = literal_array_values(positional[1]) if values.empty?
          if values.empty?
            options = %w[prefix suffix _prefix _suffix scopes instance_methods validate]
            values = keyword_keys(node) - options
          end
          return [[literal_value(positional.first), values]] unless values.empty?
        end

        keyword_hash = arguments(node).find { |argument| argument.is_a?(Prism::KeywordHashNode) }
        Array(keyword_hash&.elements).filter_map do |element|
          next unless element.is_a?(Prism::AssocNode)

          enum_name = literal_value(element.key)
          values = literal_hash_keys(element.value)
          values = literal_array_values(element.value) if values.empty?
          [enum_name, values] if enum_name && !values.empty?
        end
      end

      def decorate_enum_value(enum_name, value, node)
        prefix = keyword_value(node, 'prefix') || keyword_value(node, '_prefix')
        suffix = keyword_value(node, 'suffix') || keyword_value(node, '_suffix')
        value = "#{prefix == true ? enum_name : prefix}_#{value}" if prefix
        value = "#{value}_#{suffix == true ? enum_name : suffix}" if suffix
        value
      end

      def handle_rails_scope(node, context)
        name = literal_argument(node, index: 0)
        unless name
          record_semantic_blocker(
            :rails_generated_methods,
            node,
            context,
            'scope has a runtime-computed name',
            suggested_action: :review_generated_methods
          )
          return handled_call
        end

        definition = add_generated_methods(context, [name], node, kind: :singleton_method).first
        callable = arguments(node)[1]
        body = callable.body if callable.is_a?(Prism::LambdaNode)
        body ||= node.block.body if node.block.is_a?(Prism::BlockNode)
        if body
          scope_context = context.dup
          scope_context.current_caller_id = definition.graph_id
          scope_context.current_method_name = name
          scope_context.current_kind = :singleton_method
          scope_context.static_ancestry = false
          scope_context.flow_result = nil
          visit(body, scope_context)
          return handled_call(arguments: false)
        end

        record_semantic_blocker(
          :rails_generated_methods,
          node,
          context,
          'scope body is not a literal block or lambda',
          suggested_action: :review_generated_methods
        )
        handled_call
      end

      def literal_positional_names(node)
        arguments(node).grep_v(Prism::KeywordHashNode).filter_map do |argument|
          literal_value(argument) if literal_name?(argument)
        end
      end

      def array_keyword_values(node, key)
        hash = arguments(node).find { |argument| argument.is_a?(Prism::KeywordHashNode) }
        pair = Array(hash&.elements).find do |element|
          element.is_a?(Prism::AssocNode) && literal_value(element.key).to_s == key
        end
        literal_array_values(pair&.value)
      end

      def literal_hash_keys(node)
        return [] unless node.is_a?(Prism::HashNode) || node.is_a?(Prism::KeywordHashNode)

        Array(node.elements).filter_map do |element|
          literal_value(element.key) if element.is_a?(Prism::AssocNode) && literal_name?(element.key)
        end
      end

      def literal_array_values(node)
        return [] unless node.is_a?(Prism::ArrayNode) && !node.contains_splat?

        node.elements.filter_map { |element| literal_value(element) if literal_name?(element) }
      end

      def rails_framework_enabled?
        project.rails_enabled?
      end

      def add_generated_methods(context, names, source_node, kind: nil, defined_via: :"rails_#{source_node.name}")
        names.uniq.map do |name|
          generated_kind, separator = if kind
                                        [kind, kind == :singleton_method ? '.' : '#']
                                      else
                                        method_kind_and_separator(context)
                                      end
          add_definition(
            symbol_id: "#{context.owner}#{separator}#{name}",
            kind: generated_kind,
            source_node: source_node,
            context: context,
            defined_via: defined_via,
            owner: context.owner,
            name: name,
            visibility: :public
          )
        end
      end

      def handle_attr_macro(node, context)
        return false unless ATTR_MACROS.include?(node.name)

        owner, singleton_scope, local = macro_receiver(node, context)
        return false unless owner
        return false if local && %i[instance instance_method].include?(context.current_kind)

        override = accessor_override(node, context, owner) unless singleton_scope
        return false if override == :custom

        names, complete = accessor_names(node)
        unless complete
          record_semantic_blocker(
            :dynamic_generated_methods,
            node,
            context,
            "#{node.name} has a runtime-computed method name",
            scope_owner: owner,
            suggested_action: :make_method_name_literal
          )
        end

        kind, separator = singleton_scope ? [:singleton_method, '.'] : [:instance_method, '#']
        names.each do |name|
          add_definition(
            symbol_id: "#{owner}#{separator}#{name}",
            kind: kind,
            source_node: node,
            context: context,
            defined_via: node.name,
            owner: owner,
            name: name,
            visibility: local ? context.visibility : :public
          )
        end
        override == :forward ? false : handled_call
      end

      def handle_delegate(node, context)
        return false unless node.name == :delegate
        return false unless context.owner

        target = keyword_value(node, 'to')
        prefix = keyword_value(node, 'prefix')
        positional = arguments(node).grep_v(Prism::KeywordHashNode)
        names = positional.filter_map { |argument| literal_value(argument) if literal_name?(argument) }
        if names.length != positional.length || target.nil?
          record_semantic_blocker(
            :dynamic_generated_methods,
            node,
            context,
            'delegate name or target is not statically bounded',
            suggested_action: :make_delegate_literal
          )
        end

        names.each do |name|
          generated_name = delegated_method_name(name, target, prefix)
          kind, separator = method_kind_and_separator(context)
          id = "#{context.owner}#{separator}#{generated_name}"
          definition = add_definition(
            symbol_id: id,
            kind: kind,
            source_node: node,
            context: context,
            defined_via: :delegate,
            owner: context.owner,
            name: generated_name,
            visibility: context.visibility
          )
          record_delegate_target(definition.graph_id, target, node, context) if target
          record_delegated_message(definition.graph_id, name, node, context)
        end
        handled_call
      end

      def handle_forwardable(node, context)
        return false unless %i[def_delegator def_delegators].include?(node.name)
        return false unless context.owner

        symbols = symbol_arguments(node)
        if symbols.length < 2 || symbols.length != arguments(node).length
          record_semantic_blocker(
            :dynamic_generated_methods,
            node,
            context,
            "#{node.name} has runtime-computed delegation names",
            suggested_action: :make_delegate_literal
          )
          return handled_call
        end

        target = symbols.shift
        definitions = if node.name == :def_delegator
                        [[symbols[1] || symbols[0], symbols[0]]]
                      else
                        symbols.map { |name| [name, name] }
                      end
        definitions.each do |generated_name, delegated_name|
          kind, separator = method_kind_and_separator(context)
          id = "#{context.owner}#{separator}#{generated_name}"
          definition = add_definition(
            symbol_id: id,
            kind: kind,
            source_node: node,
            context: context,
            defined_via: node.name,
            owner: context.owner,
            name: generated_name,
            visibility: context.visibility
          )
          record_delegate_target(definition.graph_id, target, node, context)
          record_delegated_message(definition.graph_id, delegated_name, node, context)
        end
        handled_call
      end
    end
  end
end
