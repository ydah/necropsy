# frozen_string_literal: true

module Necropsy
  class GraphSelfCheck
    class Failure < StandardError; end

    def initialize(report)
      @report = report
    end

    def call
      call_site_ids = graph.call_sites.to_set(&:call_site_id)
      [
        *resolution_issues(call_site_ids),
        *derived_site_issues(call_site_ids),
        *edge_issues,
        *finding_issues
      ].sort_by { |issue| BoundedCanonicalizer.dump(issue) }
    end

    def validate!
      issues = call
      return true if issues.empty?

      summary = issues.first(10).map do |issue|
        "#{issue.fetch('code')}: #{issue.fetch('subject')}"
      end.join('; ')
      raise Failure, "Graph self-check failed with #{issues.length} issue(s): #{summary}"
    end

    private

    attr_reader :report

    def resolution_issues(call_site_ids)
      graph.resolution_records.filter_map do |record|
        resolution = record.resolution
        if resolution.status == :complete && resolution.unknown_scope
          issue('complete_resolution_has_unknown_scope', resolution.call_site_id)
        elsif !call_site_ids.include?(resolution.call_site_id)
          issue('resolution_call_site_missing', resolution.call_site_id)
        elsif resolution.target_definition_ids.any? { |definition_id| !graph.nodes.exact(definition_id) }
          issue('resolution_target_missing', resolution.call_site_id)
        end
      end
    end

    def derived_site_issues(call_site_ids)
      graph.call_sites.filter_map do |site|
        parent = site.metadata['derived_from_call_site_id']
        next unless parent

        if graph.resolution_records(site.call_site_id).empty?
          issue('derived_call_site_has_no_resolution', site.call_site_id)
        elsif !call_site_ids.include?(parent)
          issue('derived_call_site_parent_missing', site.call_site_id)
        end
      end
    end

    def edge_issues
      errors = []
      edges = graph.store.physical_edges
      incoming = graph.store.incoming_edges
      edges.each do |caller, callees|
        caller_node = graph.nodes.exact(caller)
        callees.each do |callee, ids|
          errors << issue('edge_endpoint_missing', "#{caller}->#{callee}") unless caller_node && graph.nodes.exact(callee)
          errors << issue('edge_has_no_evidence', "#{caller}->#{callee}") if ids.empty?
          ids.each do |id|
            errors << issue('edge_evidence_missing', "#{caller}->#{callee} (#{id})") unless graph.evidence_record(id)
          end
          errors << issue('incoming_edge_mismatch', "#{caller}->#{callee}") unless incoming.dig(callee, caller) == ids
        end
      end
      incoming.each do |callee, callers|
        callers.each_key do |caller|
          errors << issue('incoming_edge_mismatch', "#{caller}->#{callee}") unless edges.dig(caller, callee)
        end
      end
      errors
    end

    def finding_issues
      report.actionable_candidates.filter_map do |finding|
        blockers = graph.matching_blockers(finding.node)
        next if finding.blockers.empty? && blockers.empty?

        issue('actionable_finding_has_matching_blocker', finding.node.graph_id)
      end
    end

    def graph
      report.graph
    end

    def issue(code, subject)
      { 'code' => code, 'subject' => subject.to_s }
    end
  end
end
