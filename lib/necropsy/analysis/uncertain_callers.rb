# frozen_string_literal: true

module Necropsy
  module Analysis
    class UncertainCallers
      def initialize(graph:, reachability:)
        @graph = graph
        @reachability = reachability
      end

      def call
        active = graph.blockers.each_with_object({}.compare_by_identity) do |blocker, selected|
          selected[blocker] = true if reachable_dispatch?(blocker)
        end
        return if active.empty?

        exclude_presence_only_callers(active)
        return if active.empty?

        origins = target_origins(active)
        queue = origins.keys
        head = 0
        while head < queue.length
          caller_id = queue.fetch(head)
          head += 1
          origin = origins.fetch(caller_id)
          graph.edges_from(caller_id).each do |callee_id, evidence|
            next if origins.key?(callee_id) || reachable?(callee_id)
            next if graph.nodes.exact(callee_id).test || !invocation_edge?(evidence)

            origins[callee_id] = origin
            queue << callee_id
            add_blocker(callee_id, caller_id, *origin)
          end
        end
      end

      private

      attr_reader :graph, :reachability

      def target_origins(active)
        graph.method_nodes.each_with_object({}) do |node, origins|
          next if node.test || reachable?(node.graph_id)

          matching = graph.matching_blockers(node).select { |blocker| active.key?(blocker) }
          blocker = matching.find { |candidate| candidate.metadata.key?('call_site_id') } || matching.first
          origins[node.graph_id] = [node, blocker] if blocker
        end
      end

      def reachable_dispatch?(blocker)
        return false unless %i[dynamic_dispatch partial_dispatch unknown_dispatch].include?(blocker.kind) && blocker.caller_domain == :runtime

        metadata = blocker.metadata
        original_message = metadata['original_message'] || metadata[:original_message]
        return false if original_message == 'respond_to?' && (blocker.message != 'respond_to?' || metadata.key?('include_private'))

        reachable?(dispatch_caller(blocker))
      end

      def exclude_presence_only_callers(active)
        return unless graph.call_sites.any? { |site| reachable?(site.caller_id) && presence_reference?(site.metadata) }

        paths = Reachability::Engine.new(graph).production_paths { |evidence| invocation_edge?(evidence) }
        active.delete_if { |blocker, _| !paths.key?(dispatch_caller(blocker)) }
      end

      def dispatch_caller(blocker)
        blocker.metadata['caller_id'] || blocker.metadata[:caller_id]
      end

      def reachable?(definition_id)
        reachability.runtime_paths.key?(definition_id) || reachability.external_paths.key?(definition_id)
      end

      def invocation_edge?(evidence)
        evidence.any? { |record| !presence_reference?(record.metadata['metadata']) }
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
