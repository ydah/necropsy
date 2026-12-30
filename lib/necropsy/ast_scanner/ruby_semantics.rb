# frozen_string_literal: true

module Necropsy
  class AstScanner
    # Owns syntax-level Ruby facts while the scanner coordinates traversal.
    class RubySemantics
      NO_ARGUMENTS = { 'complete' => true, 'positional_count' => 0, 'keywords' => [].freeze }.freeze
      private_constant :NO_ARGUMENTS

      def initialize(state:, record_semantic_blocker:)
        @state = state
        @record_semantic_blocker = record_semantic_blocker
      end

      def classify_receiver(receiver, context)
        if !receiver || receiver.is_a?(Prism::SelfNode)
          if %i[constant instance].include?(context.current_kind)
            target = { kind: context.current_kind, name: context.owner, candidates: [context.owner], eval_self: true }
            target[:value_fact] = ValueFact.instance_types(target[:candidates]).to_h if context.current_kind == :instance
            return target
          end

          return { kind: receiver ? :self : :implicit, name: context.owner, candidates: [context.owner].compact }
        end

        candidates = receiver_constant_candidates(receiver, context)
        return { kind: :constant, name: resolve_candidate_group(candidates), candidates: candidates } if candidates

        if receiver.is_a?(Prism::CallNode) && receiver.name == :new
          candidates = receiver_constant_candidates(receiver.receiver, context)
          return { kind: :instance, name: resolve_candidate_group(candidates), candidates: candidates } if candidates
        end

        { kind: :unknown, name: nil, candidates: [] }
      end

      def literal_argument(node, index:)
        argument = arguments(node)[index]
        return unless literal_name?(argument)

        argument.unescaped.to_s
      end

      def literal_name?(node)
        node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)
      end

      def symbol_arguments(node)
        arguments(node).filter_map do |arg|
          next unless arg.is_a?(Prism::SymbolNode)

          arg.unescaped.to_s
        end
      end

      def arguments(node)
        node.arguments&.arguments || EMPTY_ARGUMENT_NODES
      end

      def keyword_value(node, key)
        hash = arguments(node).find { |argument| argument.is_a?(Prism::KeywordHashNode) }
        pair = hash&.elements&.find do |element|
          element.is_a?(Prism::AssocNode) && literal_value(element.key).to_s == key
        end
        literal_value(pair&.value)
      end

      def keyword_keys(node)
        hash = arguments(node).find { |argument| argument.is_a?(Prism::KeywordHashNode) }
        Array(hash&.elements).filter_map do |element|
          literal_value(element.key).to_s if element.is_a?(Prism::AssocNode)
        end
      end

      def literal_value(node)
        case node
        when Prism::SymbolNode, Prism::StringNode
          node.unescaped.to_s
        when Prism::TrueNode
          true
        when Prism::FalseNode
          false
        end
      end

      def method_signature(parameters)
        arity = case parameters&.type
                when :numbered_parameters_node then parameters.maximum
                when :it_parameters_node then 1
                end
        return method_signature(nil).merge('minimum_positionals' => arity, 'maximum_positionals' => arity) if arity

        forwarding = parameters && parameters.child_nodes.compact.any? { |parameter| parameter.type == :forwarding_parameter_node }
        keywords = Array(parameters&.keywords)
        keyword_rest = parameters&.keyword_rest
        minimum_positionals = Array(parameters&.requireds).length + Array(parameters&.posts).length
        no_keywords = !keyword_rest.nil? && keyword_rest.type == :no_keywords_parameter_node
        accepts_keywords = keywords.any? || (!keyword_rest.nil? && !no_keywords)
        {
          'complete' => !forwarding,
          'minimum_positionals' => minimum_positionals,
          'maximum_positionals' => (minimum_positionals + Array(parameters&.optionals).length unless parameters&.rest),
          'required_keywords' => keywords.select do |parameter|
            parameter.type == :required_keyword_parameter_node
          end.map { |parameter| parameter.name.to_s }.sort,
          'accepted_keywords' => keywords.map { |parameter| parameter.name.to_s }.sort,
          'accepts_keywords' => accepts_keywords,
          'no_keywords' => no_keywords,
          'keyword_rest' => !keyword_rest.nil? && !no_keywords
        }.tap do |signature|
          signature['optional_positionals'] = parameters.optionals.size if parameters&.rest && parameters.optionals.any?
        end
      end

      def call_arguments(values, offset: 0, complete: true)
        return complete ? NO_ARGUMENTS : incomplete_arguments if values.size <= offset

        values = values.drop(offset) if offset.positive?
        count = 0
        keywords = nil
        values.each do |argument|
          if argument.is_a?(Prism::KeywordHashNode)
            next if keywords

            keywords = argument.elements.filter_map do |element|
              next element.key.unescaped if element.is_a?(Prism::AssocNode) && element.key.is_a?(Prism::SymbolNode)

              complete = false
              nil
            end.sort!
          else
            complete = false if argument.is_a?(Prism::SplatNode) || argument.is_a?(Prism::ForwardingArgumentsNode)
            count += 1
          end
        end
        { 'complete' => complete, 'positional_count' => count, 'keywords' => keywords || NO_ARGUMENTS['keywords'] }
      end

      def incomplete_arguments
        { 'complete' => false, 'positional_count' => 0, 'keywords' => [] }
      end

      def constant_name(node)
        return nil unless node

        case node
        when Prism::ConstantReadNode
          node.name.to_s
        when Prism::ConstantPathNode
          prefix = node.parent ? constant_name(node.parent) : ''
          [prefix, node.name.to_s].join('::') if prefix
        end
      end

      def qualify_constant(name, namespace)
        return nil unless name
        return name.delete_prefix('::') if name.start_with?('::')
        return name if namespace.nil? || namespace.empty? || name.include?('::')

        "#{namespace}::#{name}"
      end

      def record_class_info(node, namespace, context, kind: nil, superclass: nil)
        return unless namespace

        data = class_record(namespace)
        data[:kind] = kind || (node.is_a?(Prism::ModuleNode) ? :module : :class)
        data[:production_class] = true if data[:kind] == :class && !context.test
        data[:file] = context.relative_file
        data[:line] = node.location.start_line
        return if data[:kind] == :module

        superclass = node.superclass if node.is_a?(Prism::ClassNode)
        if superclass || data[:superclass_candidates].empty?
          data[:superclass_candidates] = superclass_candidates(superclass, namespace, context.lexical_nesting, context.flow_result)
        end
        return unless superclass && data[:superclass_candidates].empty?

        data[:dynamic] = true
        @record_semantic_blocker.call(
          :dynamic_ancestry,
          superclass,
          context,
          "#{namespace} has a runtime-computed superclass",
          suggested_action: :make_superclass_static,
          scope_owner: namespace
        )
      end

      def superclass_candidates(superclass, namespace, nesting, flow = nil)
        return implicit_superclass_candidates(namespace) unless superclass
        return [nesting.first] if superclass.is_a?(Prism::SelfNode) && nesting.first

        resolved = flow&.fact_for(superclass)
        return [] if resolved && !(resolved.exact_class_object? && resolved.values.one?)

        ancestry_candidates(superclass, nesting, flow)
      end

      def ancestry_candidates(expression, nesting, flow)
        resolved = flow&.fact_for(expression)
        return resolved.values.dup if resolved&.exact_class_object? && resolved.values.one? && class_data.key?(resolved.values.first)

        name = constant_name(expression)
        return [] unless name

        head, suffix = name.delete_prefix('::').split('::', 2)
        return [] unless head

        candidates = constant_candidates(head, name.start_with?('::') ? [] : nesting)
        key = candidates.find { |candidate| class_data.key?(candidate) || @state.constant_facts.key?(candidate) }
        fact = @state.constant_facts[key]
        candidates = fact.values.dup if fact&.exact_class_object? && fact.values.one?
        suffix ? candidates.map { |candidate| "#{candidate}::#{suffix}" } : candidates
      end

      def implicit_superclass_candidates(namespace)
        return [] if namespace == 'BasicObject'
        return ['BasicObject'] if namespace == 'Object'
        return ['Module'] if namespace == 'Class'

        ['Object']
      end

      def class_record(namespace)
        class_data[namespace] ||= {
          id: namespace,
          kind: :class,
          file: nil,
          line: nil,
          superclass: nil,
          superclass_candidates: [],
          includes: [],
          prepends: [],
          extends: [],
          singleton_includes: [],
          singleton_prepends: [],
          dynamic: false
        }
      end

      def class_infos
        class_data.values.map do |data|
          superclass_candidates = data.fetch(:superclass_candidates)
          ClassInfo.new(
            id: data.fetch(:id),
            kind: data.fetch(:kind),
            file: data[:file],
            line: data[:line],
            superclass: resolve_candidate_group(superclass_candidates),
            superclass_candidates: superclass_candidates,
            dynamic: data.fetch(:dynamic),
            **module_relations(data)
          )
        end
      end

      def module_relations(data)
        test_groups = data[:test_module_relations]
        relations = {}
        %i[includes prepends extends singleton_includes singleton_prepends].each do |key|
          groups = data.fetch(key)
          if test_groups && groups.any? { |group| test_groups.key?(group) }
            (relations[:test_relations] ||= {})[key.to_s] = resolve_candidate_groups(groups)
            groups = groups.reject { |group| test_groups.key?(group) }
          end
          relations[key] = resolve_candidate_groups(groups)
        end
        relations
      end

      def resolve_candidate_groups(groups)
        Array(groups).filter_map { |group| resolve_candidate_group(Array(group)) }.uniq
      end

      def resolve_candidate_group(group)
        group.find { |candidate| class_data.key?(candidate) } || (CORE_CONSTANTS.include?(group.last) ? group.last : group.first)
      end

      def constant_candidates(name, lexical_nesting)
        return [name.delete_prefix('::')] if name.start_with?('::')

        nesting = Array(lexical_nesting).compact
        return [name] if nesting.empty?

        head, *rest = name.split('::')
        suffix = rest.empty? ? '' : "::#{rest.join('::')}"
        candidates = nesting.map { |namespace| "#{namespace}::#{head}#{suffix}" }
        inherited_namespaces(nesting.first).each do |ancestor|
          candidates << "#{ancestor}::#{head}#{suffix}"
        end
        candidates << name
        candidates.uniq
      end

      def inherited_namespaces(namespace, seen = Set.new)
        return [] unless namespace && seen.add?(namespace)

        data = class_data[namespace]
        return [] unless data

        Array(data[:superclass_candidates]).flat_map do |superclass|
          [superclass, *inherited_namespaces(superclass, seen)]
        end.uniq
      end

      private

      def receiver_constant_candidates(expression, context)
        return unless expression.is_a?(Prism::ConstantReadNode) || expression.is_a?(Prism::ConstantPathNode)

        fact = context.flow_result&.fact_for(expression)
        if fact && expression.is_a?(Prism::ConstantPathNode)
          return fact.values if fact.exact_class_object?

          return
        end
        return if fact.equal?(UNKNOWN_CONSTANT_FACT)

        name = constant_name(expression)
        constant_candidates(name, context.lexical_nesting) if name
      end

      def class_data
        @state.class_data
      end
    end
  end
end
