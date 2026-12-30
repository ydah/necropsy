# frozen_string_literal: true

require_relative 'evidence_store'

module Necropsy
  module Graph
    class EvidenceLedger
      include EvidenceStore

      public :normalize_projection, :projected_evidence_records, :projected_evidence_ids

      alias stored_evidence_records evidence_records
      alias stored_evidence_record evidence_record
      alias stored_evidence_collisions evidence_collisions

      def initialize(graph)
        @graph = graph
        initialize_evidence_store
      end

      def bind(graph)
        @graph = graph
      end

      def duplicate_with(memo)
        return memo.fetch(self) if memo.key?(self)

        copy = dup
        copy.send(:initialize_evidence_encoder)
        memo[self] = copy
        (instance_variables - %i[@graph @idle_evidence_encoders]).each do |name|
          copy.instance_variable_set(name, yield(instance_variable_get(name), memo))
        end
        copy
      end

      def register(evidence, domain: :runtime, canonical_payload: nil)
        register_evidence(evidence, domain: domain, canonical_payload: canonical_payload)
      end

      def with_identity(evidence)
        evidence_with_identity(evidence)
      end

      def payload_registered?(evidence, canonical_payload: nil)
        evidence_payload_registered?(evidence, canonical_payload: canonical_payload)
      end

      private

      def store
        @graph.store
      end

      def observation
        @graph.observation
      end

      def add_blocker(blocker)
        @graph.add_blocker(blocker)
      end

      def remove_blockers_matching(...)
        @graph.send(:remove_blockers_matching, ...)
      end

      def rebuild_incoming_edges
        @graph.send(:rebuild_incoming_edges)
      end
    end
  end
end
