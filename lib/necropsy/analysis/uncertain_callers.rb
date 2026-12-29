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
        return unless dispatches.each_key.any? { |caller_id| reachable?(caller_id) }

        production = Reachability::Engine.new(graph).production_paths { |evidence| invocation_edge?(evidence) }
        seeds = dispatches.filter_map { |caller_id, blockers| blockers if production.key?(caller_id) }.flatten(1)
        queue = []
        origins = {}
        pending = {}
        enqueue_target = lambda do |node, blocker|
          callee_id = node.graph_id
          next if node.test || origins.key?(callee_id) || production.key?(callee_id)

          origins[callee_id] = [node, blocker]
          queue << callee_id
        end
        activate_targets(seeds, pending, &enqueue_target)

        head = 0
        while head < queue.length
          caller_id = queue.fetch(head)
          head += 1
          activate_targets(dispatches[caller_id], pending, &enqueue_target) if dispatches.key?(caller_id)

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

            yield node, blocker
            false
          end
        end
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

      def add_blocker(callee_id, caller_id, target, origin_blocker)
        return if graph.dynamic_alive?(callee_id) || graph.matching_blockers(callee_id).any?

        graph.add_blocker(Blocker.new(
                            kind: :uncertain_caller,
                            scope_kind: :definition,
                            scope_value: callee_id,
                            source: :reachability,
                            reason: "May be called through #{target.symbol_id}, a possible target of unresolved dispatch",
                            suggested_action: :review_receiver_flow,
                            metadata: origin_blocker.metadata.slice('caller_id', 'call_site_id', 'file', 'line').merge(
                              'target_definition_id' => target.graph_id, 'via_definition_id' => caller_id
                            )
                          ))
      end
    end
  end
end
