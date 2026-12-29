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

      def initialize
        @sources = {}.compare_by_identity
        @reads = []
        @lazy = []
        @escaped = {}.compare_by_identity
        @open = {}.compare_by_identity
        @incomplete = {}.compare_by_identity
      end

      def literal_owner(node, fact)
        case node
        when Prism::ArrayNode then 'Array'
        when Prism::HashNode then 'Hash'
        else
          return unless fact&.kind == :container && fact.exact && !@escaped[fact]

          RubyProtocols::CONTAINER_OWNERS[fact.summary&.fetch('type', nil)]
        end
      end

      def escape(node, fact)
        key = fact if fact&.origin == 'call_result' || fact&.kind == :container
        key ||= node if !fact && node.is_a?(Prism::CallNode)
        @escaped[key] = true if key
      end

      def record_call(node, context, site, receiver_fact)
        if ENUMERATOR_READS.include?(site.message)
          record_enumerator(node, context, site, receiver_fact)
        elsif receiver_fact&.origin == 'call_result' && TABLE_CHANGES.include?(site.message)
          @open[receiver_fact] = true
        end
      end

      def link_reads
        return if @sources.empty?

        link_lazy_transforms if @lazy.any?
        if @incomplete.any?
          @sources.each_value do |source, _, flow|
            source.metadata['enumerator_consumption_unknown'] = true if @incomplete[flow]
          end
        end
        @reads.each do |fact, reader, captured|
          source, = @sources[fact]
          next unless source

          reader.metadata['receiver_call_site_id'] = source.call_site_id unless captured || @open[fact] || @escaped[fact]
          mark_chain(fact, 'enumerator_consumed') unless reader.metadata['empty_iteration'] || RubyProtocols.deferred_enumerator?(reader)
        end
        @escaped.each_key { |key| mark_chain(key, 'enumerator_escaped') }
      end

      private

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
        receiver = receiver_fact&.origin == 'call_result' ? receiver_fact : node.receiver
        site.metadata['empty_iteration'] = true if empty_iteration?(site, node)
        deferred = RubyProtocols.deferred_enumerator?(site)
        if !site.metadata['finite_dynamic_dispatch'] && (deferred || lazy_transform?(site))
          result = flow&.fact_for(node)
          key = result&.origin == 'call_result' ? result : node
          bounded_flow = flow if flow&.issues&.include?('step_budget')
          @sources[key] = [site, receiver, bounded_flow] if deferred
          @lazy << key if site.message == 'lazy'
          escape(node, result) if context.current_method_name && result && flow.return_fact.equal?(result)
        end
        if receiver_fact&.origin == 'call_result' || receiver.is_a?(Prism::CallNode)
          captured = node.receiver.is_a?(Prism::LocalVariableReadNode) && node.receiver.depth.positive?
          @reads << [receiver, site, captured, key]
        elsif !deferred && !receiver_fact && receiver.is_a?(Prism::LocalVariableReadNode) && flow&.issues&.include?('step_budget')
          @incomplete[flow] = true
        end
      end

      def lazy_transform?(site)
        LAZY_TRANSFORMS.include?(site.message) || (site.message == 'zip' && %w[none nil].include?(site.metadata['block_kind']))
      end

      def empty_iteration?(site, node)
        return false unless ITERATION_LIMITS.include?(site.message)

        count = node.arguments&.arguments&.[](site.metadata['dynamic_dispatch'] ? 1 : 0)
        count.is_a?(Prism::IntegerNode) && (count.value.negative? || (count.value.zero? && site.message != 'drop'))
      end

      def mark_chain(key, flag)
        source, previous = @sources[key]
        while source && !source.metadata[flag] && !source.metadata['empty_iteration']
          source.metadata[flag] = true
          source, previous = @sources[previous]
        end
      end
    end
  end
end
