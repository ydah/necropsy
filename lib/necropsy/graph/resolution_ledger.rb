# frozen_string_literal: true

require_relative 'resolution_store'

module Necropsy
  module Graph
    class ResolutionLedger
      include ResolutionStore

      public :unique_call_site, :register_result_resolutions, :refresh_resolution_derived_state

      alias stored_resolution_records resolution_records
      alias stored_resolution_status_counts resolution_status_counts
      alias stored_call_sites_resolving_definition call_sites_resolving_definition
      alias stored_resolution_conflicts resolution_conflicts
      alias stored_resolution_issues resolution_issues
      alias stored_register_result_resolutions register_result_resolutions
      alias stored_refresh_resolution_derived_state refresh_resolution_derived_state

      def initialize(graph)
        @graph = graph
        initialize_resolution_store
      end

      def bind(graph)
        @graph = graph
      end

      def duplicate_with(memo)
        return memo.fetch(self) if memo.key?(self)

        copy = dup
        memo[self] = copy
        instance_variables.each do |name|
          next if name == :@graph

          copy.instance_variable_set(name, yield(instance_variable_get(name), memo))
        end
        copy
      end

      def register_call_site(site)
        call_site_id = site.call_site_id
        if (existing = @call_sites_by_id[call_site_id])
          return false if existing.include?(site)

          raise Error, "Conflicting derived call site identity: #{call_site_id}"
        end

        call_sites << site
        @call_sites_by_id[call_site_id] = [site]
        true
      end

      private

      def store
        @graph.store
      end

      def nodes
        @graph.nodes
      end

      def call_sites
        @graph.call_sites
      end

      def observation
        @graph.observation
      end

      def evidence_record(evidence_id)
        @graph.evidence_record(evidence_id)
      end

      def add_blocker(blocker)
        @graph.add_blocker(blocker)
      end

      def remove_blockers_matching(...)
        @graph.send(:remove_blockers_matching, ...)
      end
    end
  end
end
