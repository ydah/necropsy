# frozen_string_literal: true

module Necropsy
  module Analysis
    class UncertainCallers
      def initialize(graph:, reachability:)
        @graph = graph
        @reachability = reachability
      end

      def call
        dispatches = graph.blockers.select { |blocker| unresolved_invocation?(blocker) }.group_by { |blocker| dispatch_caller(blocker) }
        constructors = graph.call_sites_for_message('new').select { |site| unknown_constructor_call?(site) }.group_by(&:caller_id)
        return unless dispatches.each_key.any? { |id| reachable?(id) } || constructors.each_key.any? { |id| reachable?(id) }

        production = Reachability::Engine.new(graph).production_paths { |evidence| invocation_edge?(evidence) }
        seeds = dispatches.filter_map { |caller_id, blockers| blockers if production.key?(caller_id) }.flatten(1)
        queue = []
        origins = {}
        pending = {}
        constructor_shapes = Set.new
        enqueue_target = lambda do |node, metadata|
          callee_id = node.graph_id
          next if node.test || origins.key?(callee_id) || production.key?(callee_id)

          origins[callee_id] = [node, metadata]
          queue << callee_id
        end
        activate_targets(seeds, pending, &enqueue_target)
        constructors.each do |caller_id, sites|
          activate_initializers(sites, constructor_shapes, &enqueue_target) if production.key?(caller_id)
        end

        head = 0
        while head < queue.length
          caller_id = queue.fetch(head)
          head += 1
          activate_targets(dispatches[caller_id], pending, &enqueue_target) if dispatches.key?(caller_id)
          activate_initializers(constructors[caller_id], constructor_shapes, &enqueue_target) if constructors.key?(caller_id)

          origin = origins.fetch(caller_id)
          graph.edges_from(caller_id).each do |callee_id, evidence|
            next if origins.key?(callee_id) || production.key?(callee_id)
            next if graph.nodes.exact(callee_id).test || !invocation_edge?(evidence)

            origins[callee_id] = origin
            queue << callee_id
            add_blocker(callee_id, caller_id, *origin) unless reachable?(callee_id)
          end
        end
      end

      private

      attr_reader :graph, :reachability

      def activate_targets(blockers, pending)
        with_site, without_site = blockers.partition { |blocker| blocker.metadata.key?('call_site_id') }
        (with_site + without_site).each do |blocker|
          key = graph.blocker_scope_key(blocker)
          candidates = pending[key] ||= graph.methods_in_blocker_scope(blocker)
          next if candidates.empty?

          metadata = blocker.metadata
          known = Array(metadata['known_target_definition_ids'] || metadata[:known_target_definition_ids]).to_set(&:to_s)
          # Later dispatches sharing this scope only need to check the known targets skipped so far.
          pending[key] = candidates.select do |node|
            next true if known.include?(node.graph_id)

            yield node, blocker.metadata
            false
          end
        end
      end

      def activate_initializers(sites, shapes)
        sites.each do |site|
          arguments = site.metadata['arguments']
          shape = arguments if arguments.is_a?(Hash) && (arguments['complete'] || arguments[:complete])
          next unless shapes.add?(shape)

          metadata = site.to_h.slice('caller_id', 'call_site_id', 'file', 'line')
          graph.uncertain_constructor_initializers(site).each do |target|
            add_blocker(target.graph_id, site.caller_id, target, metadata) unless reachable?(target.graph_id)
            yield target, metadata
          end
        end
      end

      def unknown_constructor_call?(site)
        return false if site.test || site.dynamic || site.receiver_kind != :unknown || site.receiver_name

        metadata = site.metadata
        metadata['original_message'] == 'new' && !metadata['symbol_reference'] &&
          Array(metadata['receiver_candidates']).empty? && !metadata.dig('receiver_value_fact', 'exact')
      end

      def unresolved_invocation?(blocker)
        return false unless %i[dynamic_dispatch partial_dispatch unknown_dispatch].include?(blocker.kind) && blocker.caller_domain == :runtime

        metadata = blocker.metadata
        original_message = metadata['original_message'] || metadata[:original_message]
        return true unless original_message == 'respond_to?'

        blocker.message == 'respond_to?' && !metadata.key?('include_private') && !metadata.key?(:include_private)
      end

      def dispatch_caller(blocker)
        blocker.metadata['caller_id'] || blocker.metadata[:caller_id]
      end

      def reachable?(definition_id)
        reachability.runtime_paths.key?(definition_id) || reachability.external_paths.key?(definition_id)
      end

      def invocation_edge?(evidence)
        evidence.any? { |record| record.grade != :observed && !presence_reference?(record.metadata['metadata']) }
      end

      def presence_reference?(metadata)
        metadata.is_a?(Hash) && metadata['symbol_reference'] && metadata['original_message'] == 'respond_to?'
      end

      def add_blocker(callee_id, caller_id, target, metadata)
        return if graph.dynamic_alive?(callee_id) || graph.matching_blockers(callee_id).any?

        reason = if callee_id == target.graph_id
                   'Class#new may invoke this initializer through an unresolved receiver'
                 else
                   "May be called through #{target.symbol_id}, a possible target of unresolved dispatch"
                 end
        graph.add_blocker(Blocker.new(
                            kind: :uncertain_caller,
                            scope_kind: :definition,
                            scope_value: callee_id,
                            source: :reachability,
                            reason: reason,
                            suggested_action: :review_receiver_flow,
                            metadata: metadata.slice('caller_id', 'call_site_id', 'file', 'line').merge(
                              'target_definition_id' => target.graph_id, 'via_definition_id' => caller_id
                            )
                          ))
      end
    end
  end
end
