# frozen_string_literal: true

module Necropsy
  class AstScanner
    class CollectionFlow
      ENUMERATOR_READS = (RubyProtocols::ENUMERABLE_MESSAGES | %w[
        each eager enum_for force next next_values peek peek_values to_enum with_index with_object
      ]).freeze
      LAZY_TRANSFORMS = %w[
        collect collect_concat compact drop drop_while eager enum_for filter filter_map find_all flat_map
        grep grep_v map reject select take take_while to_enum uniq with_index
      ].to_set.freeze
      ITERATION_LIMITS = %w[cycle drop each_cons each_slice first max max_by min min_by take].to_set.freeze
      TABLE_CHANGES = %w[extend singleton_class define_singleton_method instance_eval instance_exec].freeze
      PASSIVE_READS = %w[size inspect class object_id __id__ equal? frozen? nil? rewind feed respond_to?].to_set.freeze

      def initialize
        @sources = {}.compare_by_identity
        @argument_reads = []
        @reads = []
        @lazy = []
        @escaped = {}.compare_by_identity
        @open = {}.compare_by_identity
        @incomplete = {}.compare_by_identity
      end

      def literal_owner(node, fact)
        return 'Range' if literal_range(node)

        case node
        when Prism::ArrayNode then 'Array'
        when Prism::HashNode then 'Hash'
        else
          return unless fact&.kind == :container && fact.exact && !@escaped[fact]

          RubyProtocols::CONTAINER_OWNERS[fact.summary&.fetch('type', nil)]
        end
      end

      def escape(node, fact)
        key = source_key(node, fact)
        key ||= fact if fact&.kind == :container
        @escaped[key] = true if key
      end

      def record_join(result, inputs)
        return unless inputs.any? do |value|
          value.origin == 'call_result' || value.exact_instance_types? || value.exact_class_object? ||
          value.kind == :container || @joins&.key?(value)
        end

        (@joins ||= {}.compare_by_identity)[result] = inputs
      end

      def alternatives(fact)
        return unless @joins&.key?(fact)

        pending = @joins.fetch(fact).dup
        seen = {}.compare_by_identity
        values = []
        while (input = pending.pop)
          next if seen.key?(input)

          seen[input] = true
          children = @joins[input]
          children ? pending.concat(children) : values << input
        end
        values
      end

      def possible_instances(fact)
        inputs = alternatives(fact)
        return unless inputs

        owners = inputs.select(&:exact_instance_types?).flat_map(&:values)
        ValueFact.instance_types(owners, origin: :possible_collection_input).to_h if owners.any?
      end

      def record_syntax_read(node, fact, &emit)
        key = source_key(node, fact)
        (@possible_reads ||= []) << fact if captured_read?(node) && fact&.kind == :container
        (@syntax_reads ||= []) << [key, captured_read?(node), emit] if key
      end

      def possible_read(node, context)
        key = contained_key(node, context.flow_result&.fact_for(node))
        (@possible_reads ||= []) << key if key
      end

      def record_block_result(block, context)
        possible_read(block.body.body.last, context) if block.body.is_a?(Prism::StatementsNode)
      end

      def record_container(node, context)
        flow = context.flow_result
        container = flow&.fact_for(node) || node
        node.elements.each do |element|
          value = element.is_a?(Prism::AssocNode) ? element.value : element
          key = contained_key(value, flow&.fact_for(value))
          next unless key

          @contents ||= {}.compare_by_identity
          (@contents[container] ||= []) << key
        end
        (@possible_reads ||= []) << container if context.current_method_name && flow&.return_fact.equal?(container)
      end

      def expanded_arguments(node, context)
        arguments = node.arguments&.arguments || []
        arguments.any?(Prism::SplatNode) ? expand_splats(arguments, context.flow_result) : arguments
      end

      def record_arguments(node, context, site = nil)
        arguments = node.arguments&.arguments || []
        offset = site&.metadata&.fetch('dynamic_dispatch', false) ? 1 : 0
        collection = site && %w[chain zip].include?(site.message) && !site.metadata['finite_dynamic_dispatch']
        if collection
          arguments = expand_splats(arguments, context.flow_result) if arguments.any?(Prism::SplatNode)
          facts = arguments.map do |argument|
            fact = context.flow_result&.fact_for(argument)
            fact&.exact_class_object? ? fact.to_h : possible_instances(fact) || yield(argument, fact)
          end
          site.metadata['collection_argument_facts'] = facts if facts.any? && facts != site.metadata['argument_value_facts']
        end
        arguments.each_with_index do |argument, index|
          fact = context.flow_result&.fact_for(argument)
          key = source_key(argument, fact)
          if collection && index >= offset && key && !@joins&.key?(key) && !captured_read?(argument)
            @argument_reads << [key, site, index - offset]
          else
            escape(argument, fact)
          end
        end
        return unless collection

        site.metadata['collection_argument_sizes'] = arguments.drop(offset).map do |argument|
          collection_argument_size(argument)
        end
      end

      def record_call(node, context, site, receiver_fact)
        if (receiver_fact&.kind == :container || node.receiver.is_a?(Prism::ArrayNode) || node.receiver.is_a?(Prism::HashNode)) &&
           !PASSIVE_READS.include?(site&.message)
          (@possible_reads ||= []) << (receiver_fact || node.receiver)
        end
        if site && (ENUMERATOR_READS.include?(site.message) || site.metadata['enumerator_alias'])
          possible = possible_instances(receiver_fact)
          site.metadata['possible_collection_receiver'] = possible if possible
          if site.metadata['core_container'] && %w[chain lazy zip].include?(site.message)
            size = literal_array_size(node.receiver) || literal_range_size(node.receiver)
            site.metadata['collection_receiver_size'] = size unless size.nil?
          end
          record_enumerator(node, context, site, receiver_fact)
        elsif (key = source_key(node.receiver, receiver_fact))
          if PASSIVE_READS.include?(site&.message)
            @reads << [key, site, captured_read?(node.receiver)]
          else
            @open[key] = true if TABLE_CHANGES.include?(site&.message)
            (@possible_reads ||= []) << key
          end
        end
      end

      def link_reads
        return if @sources.empty?

        link_lazy_transforms if @lazy.any?
        @syntax_reads&.each do |key, captured, emit|
          @reads << [key, emit.call, captured] if @sources.key?(key)
        end
        if @incomplete.any?
          @sources.each_value do |source, _, flow|
            source.metadata['enumerator_consumption_unknown'] = true if @incomplete[flow]
          end
        end
        @reads.each do |fact, reader, captured|
          source, = @sources[fact]
          next unless source || @joins&.key?(fact)

          uncertain = !source || captured || @open[fact] || @escaped[fact]
          reader.metadata['receiver_call_site_id'] = source.call_site_id unless uncertain
          reader.metadata['empty_iteration'] = true if PASSIVE_READS.include?(reader.message)
          forward_reader_arguments(source, reader) if source&.metadata&.key?('enumerator_arguments')
          next if reader.metadata['empty_iteration'] || RubyProtocols.deferred_enumerator?(reader)

          mark_chain(fact, 'enumerator_consumed', uncertain: uncertain)
        end
        @argument_reads.each do |key, site, index|
          source, = @sources[key]
          next unless source && source.caller_id == site.caller_id

          if @open[key]
            @escaped[key] = true
            next
          end

          (site.metadata['collection_argument_source_ids'] ||= {})[index.to_s] = source.call_site_id unless @escaped[key]
        end
        @escaped.each_key { |key| mark_chain(key, 'enumerator_escaped') }
        @possible_reads&.each { |key| mark_chain(key, 'enumerator_escaped') }
      end

      private

      def contained_key(node, fact)
        return fact || node if fact&.kind == :container || node.is_a?(Prism::ArrayNode) || node.is_a?(Prism::HashNode)

        source_key(node, fact)
      end

      def forward_reader_arguments(source, reader)
        return unless %w[each each_entry entries reverse_each to_a to_h].include?(reader.message)

        extra = reader.metadata['arguments']
        return unless extra && (!extra['complete'] || extra['positional_count'].positive? || extra['keywords'].any?)

        original = source.metadata.fetch('enumerator_arguments')
        # Enumerator#each appends arguments and passes both keyword hashes as positional arguments.
        count = [original, extra].sum { |args| args['positional_count'] + (args['keywords'].empty? ? 0 : 1) }
        forwarded = { 'complete' => original['complete'] && extra['complete'], 'positional_count' => count, 'keywords' => [] }
        previous = source.metadata['enumerator_reader_arguments']
        forwarded['complete'] = false if previous && previous != forwarded
        source.metadata['enumerator_reader_arguments'] = forwarded
      end

      def source_key(node, fact)
        return fact if fact&.origin == 'call_result' || @joins&.key?(fact)

        node if !fact && node.is_a?(Prism::CallNode)
      end

      def captured_read?(node)
        node.is_a?(Prism::LocalVariableReadNode) && node.depth.positive?
      end

      def literal_array_size(node)
        return unless node.is_a?(Prism::ArrayNode) && !node.contains_splat?

        node.elements.size
      end

      def literal_range(node)
        node = node.body.body.first if node.is_a?(Prism::ParenthesesNode) && node.body.is_a?(Prism::StatementsNode) && node.body.body.one?
        node if node.is_a?(Prism::RangeNode)
      end

      def literal_range_size(node)
        range = literal_range(node)
        return unless range&.left.is_a?(Prism::IntegerNode) && range.right.is_a?(Prism::IntegerNode)

        [range.right.value - range.left.value + (range.exclude_end? ? 0 : 1), 0].max
      end

      def expand_splats(arguments, flow)
        arguments.flat_map do |argument|
          next argument unless argument.is_a?(Prism::SplatNode)

          array = literal_array(argument.expression, flow)
          next argument unless array

          array.contains_splat? ? expand_splats(array.elements, flow) : array.elements
        end
      end

      def literal_array(expression, flow)
        return expression if expression.is_a?(Prism::ArrayNode)

        fact = flow&.fact_for(expression)
        return unless fact&.kind == :container && fact.exact && !@escaped[fact]

        @literal_arrays ||= {}.compare_by_identity
        arrays = @literal_arrays[flow] ||= flow.value_facts.each_with_object({}.compare_by_identity) do |(node, value), index|
          index[value] = node if node.is_a?(Prism::ArrayNode)
        end
        arrays[fact]
      end

      def collection_argument_size(node)
        return false if %i[integer_node float_node rational_node imaginary_node nil_node true_node false_node symbol_node].include?(node.type)

        literal_array_size(node)
      end

      def link_lazy_transforms
        consumers = {}.compare_by_identity
        @reads.each do |key, reader, _, result|
          (consumers[key] ||= []) << [reader, result] if result
        end
        while (key = @lazy.pop)
          consumers.delete(key)&.each do |reader, result|
            reader.metadata['lazy_transform'] = true
            @sources[result] ||= [reader, key]
            @lazy << result unless reader.message == 'eager'
          end
        end
      end

      def record_enumerator(node, context, site, receiver_fact)
        flow = context.flow_result
        receiver = source_key(node.receiver, receiver_fact) || node.receiver
        record_iteration_limit(site, node)
        deferred = RubyProtocols.deferred_enumerator?(site)
        if (site.metadata['enumerator_methods'] || !site.metadata['finite_dynamic_dispatch']) && (deferred || lazy_transform?(site))
          result = flow&.fact_for(node)
          key = result&.origin == 'call_result' ? result : node
          bounded_flow = flow if flow&.issues&.include?('step_budget')
          @sources[key] = [site, receiver, bounded_flow] if deferred
          @lazy << key if site.message == 'lazy'
          escape(node, result) if context.current_method_name && result && flow.return_fact.equal?(result)
          @escaped[flow.return_fact] = true if context.current_method_name && flow && @joins&.key?(flow.return_fact)
        end
        if receiver_fact&.origin == 'call_result' || receiver.is_a?(Prism::CallNode) || @joins&.key?(receiver)
          captured = captured_read?(node.receiver)
          @reads << [receiver, site, captured, key]
        elsif !deferred && !receiver_fact && receiver.is_a?(Prism::LocalVariableReadNode) && flow&.issues&.include?('step_budget')
          @incomplete[flow] = true
        end
      end

      def lazy_transform?(site)
        LAZY_TRANSFORMS.include?(site.message) || (site.message == 'zip' && %w[none nil].include?(site.metadata['block_kind']))
      end

      def record_iteration_limit(site, node)
        return unless ITERATION_LIMITS.include?(site.message)

        count = node.arguments&.arguments&.[](site.metadata['dynamic_dispatch'] ? 1 : 0)
        return unless count.is_a?(Prism::IntegerNode)

        if count.value.negative? || (count.value.zero? && site.message != 'drop')
          site.metadata['empty_iteration'] = true
        elsif %w[first take].include?(site.message)
          site.metadata['collection_iteration_limit'] = count.value
        end
      end

      def mark_chain(key, flag, uncertain: false)
        while key
          @contents&.delete(key)&.each { |member| mark_chain(member, 'enumerator_escaped') }
          if (inputs = alternatives(key))
            inputs.each { |input| mark_chain(input, flag, uncertain: true) }
            break
          end
          source, key = @sources[key]
          break if !source || source.metadata[flag] || source.metadata['empty_iteration']

          if source.metadata.key?('collection_argument_sizes')
            source.metadata[uncertain ? 'enumerator_escaped' : flag] = true
            break
          end

          source.metadata[flag] = true
        end
      end
    end
  end
end
