# frozen_string_literal: true

require 'open3'
require_relative '../artifact_loader'
require_relative 'revision_diff'
module Necropsy
  module Guardrail
    class Diff
      GRAPH_FIELDS = %w[nodes edges entry_points resolutions].freeze

      def self.changed_files(root:, diff_base:)
        stdout, stderr, status = Open3.capture3('git', '-C', root, 'diff', '--relative', '--name-only', '-z', "#{diff_base}...HEAD")
        unless status.success?
          detail = stderr.strip.empty? ? 'unknown git error' : stderr.strip
          raise Error, "Could not determine changed files from #{diff_base}: #{detail}"
        end

        stdout.split("\0").to_set
      end

      def self.compare_reports(base_path:, head_path:)
        new(
          base: ArtifactLoader.load_mapping(base_path, label: 'Base diff report', graph_fields: GRAPH_FIELDS),
          head: ArtifactLoader.load_mapping(head_path, label: 'Head diff report', graph_fields: GRAPH_FIELDS)
        ).compare
      end

      def self.compare_revisions(root:, base_revision:, head_revision: nil, config_path: nil)
        RevisionDiff.compare(
          root: root,
          base_revision: base_revision,
          head_revision: head_revision,
          config_path: config_path
        )
      end

      def initialize(base:, head:)
        validate_report!(base, 'Base diff report')
        validate_report!(head, 'Head diff report')
        @base = base
        @head = head
        base_inputs = base.dig('artifact_provenance', 'inputs') || {}
        head_inputs = head.dig('artifact_provenance', 'inputs') || {}
        @finding_scope_reason = finding_scope_reason(base_inputs, head_inputs)
        @validation = report_comparability(base_inputs['configuration_sha256'], head_inputs['configuration_sha256'])
      end

      def compare
        base_findings = findings_by_definition(@base)
        head_findings = findings_by_definition(@head)
        base_graph = @base['graph'] || {}
        head_graph = @head['graph'] || {}
        {
          'schema_version' => 1,
          'base' => report_identity(@base),
          'head' => report_identity(@head),
          'newly_unreachable' => newly_unreachable(base_findings, head_findings, base_graph, head_graph),
          'newly_reachable' => newly_reachable(base_findings, head_findings, head_graph),
          'newly_blocked' => state_changes(base_findings, head_findings, 'blocked'),
          'blocker_removed' => blocker_removed(base_findings, head_findings),
          'entry_point_removed' => difference_ids(base_graph['entry_points'], head_graph['entry_points']),
          'load_unit_unrooted' => load_unit_diff(@base, @head),
          'dispatch_became_partial' => dispatch_changes(base_graph, head_graph),
          'analysis_health_changed' => health_change(@base, @head),
          'public_surface_changed' => public_surface_changes(base_graph, head_graph),
          'runtime_evidence_invalidated' => runtime_evidence_invalidated(@base, @head)
        }.merge('validation' => @validation)
      end

      private

      def findings_by_definition(report)
        Array(report['findings']).each_with_object({}) do |finding, result|
          node = finding['node'] || {}
          key = node['definition_id'] || finding['physical_fingerprint'] || finding['fingerprint']
          result[key] = finding if key
        end
      end

      def newly_unreachable(base, head, base_graph, head_graph)
        return [] unless @validation.fetch('comparable') && analysis_complete?(@head)

        added = head.select { |id, finding| candidate?(finding) && !candidate?(base[id]) }
        return [] if added.empty?

        ids = added.keys.to_set(&:to_s)
        before = incoming_edges(base_graph, ids)
        after = incoming_edges(head_graph, ids)
        added.map do |id, finding|
          finding_with_witness(finding, before.fetch(id.to_s, []), after.fetch(id.to_s, []))
        end.sort_by { |finding| sort_key(finding) }
      end

      def newly_reachable(base, head, graph)
        return [] unless @validation.fetch('comparable') && analysis_complete?(@head)

        witnesses = nil
        base.filter_map do |definition_id, finding|
          next unless candidate?(finding)
          next if head.key?(definition_id)

          witnesses ||= reachable_definitions(graph)
          next unless witnesses.include?(definition_id.to_s)

          finding_identity(finding).merge('state' => 'newly_reachable')
        end.sort_by { |finding| sort_key(finding) }
      end

      def state_changes(base, head, state)
        return [] if @finding_scope_reason

        head.filter_map do |definition_id, finding|
          next unless finding['classification'].to_s == state

          previous = base[definition_id]
          next if previous && previous['classification'].to_s == state

          finding_identity(finding).merge('state' => "newly_#{state}")
        end.sort_by { |finding| sort_key(finding) }
      end

      def blocker_removed(base, head)
        return [] if @finding_scope_reason

        base.filter_map do |definition_id, finding|
          next unless finding['classification'].to_s == 'blocked'

          current = head[definition_id]
          next unless current.nil? || current['classification'].to_s != 'blocked'

          finding_identity(finding).merge('state' => 'blocker_removed')
        end.sort_by { |finding| sort_key(finding) }
      end

      def finding_with_witness(finding, base_incoming, head_incoming)
        removed_incoming = base_incoming.dup
        if head_incoming.any? && base_incoming.any?
          retained = head_incoming.to_set { |edge| edge_identity(edge) }
          removed_incoming.reject! { |edge| retained.include?(edge_identity(edge)) }
        end
        current_incoming = head_incoming.empty? ? base_incoming : head_incoming
        finding_identity(finding).merge(
          'state' => 'newly_unreachable',
          'proof_obligations' => %w[source load dispatch framework external_contract dynamic_evidence],
          'incoming_edges' => current_incoming,
          'base_incoming_edges' => base_incoming,
          'head_incoming_edges' => head_incoming,
          'removed_incoming_edges' => removed_incoming,
          'last_incoming_edge' => current_incoming.last
        ).compact
      end

      def incoming_edges(graph, ids)
        indexed = {}
        Array(graph['edges']).each do |edge|
          id = edge['callee_id']
          (indexed[id] ||= []) << edge if ids.include?(id)
        end
        indexed.each_value { |edges| edges.sort_by! { |edge| edge_identity(edge) } if edges.size > 1 }
      end

      def edge_identity(edge)
        [edge['caller_id'].to_s, edge['callee_id'].to_s, edge['call_site_id'].to_s]
      end

      def finding_identity(finding)
        node = finding['node'] || {}
        {
          'definition_id' => node['definition_id'] || finding['physical_fingerprint'],
          'symbol_id' => node['symbol_id'] || node['id'],
          'file' => node['file'],
          'line' => node['line'],
          'classification' => finding['classification'],
          'actionability' => finding['actionability'],
          'confidence' => finding['confidence']
        }.compact
      end

      def candidate?(finding)
        return false unless finding

        actionability = finding['actionability'].to_s
        return %w[review_candidate verified_candidate].include?(actionability) if actionability != ''

        %w[unreachable unused].include?(finding['classification'].to_s) &&
          Array(finding['blockers']).empty?
      end

      def reachable_definitions(graph)
        pending = entry_point_ids(graph)
        reachable = pending.to_set
        return reachable if pending.empty?

        adjacency = {}
        Array(graph['edges']).each do |edge|
          next unless edge_has_evidence?(edge)

          (adjacency[edge['caller_id']] ||= []) << edge['callee_id']
        end
        while (caller = pending.pop)
          adjacency[caller]&.each { |callee| pending << callee if reachable.add?(callee) }
        end
        Array(graph['nodes']).to_set { |node| node['definition_id'] } & reachable
      end

      def edge_has_evidence?(edge)
        Array(edge['evidence_ids']).any? || Array(edge['evidences']).any?
      end

      def entry_point_ids(graph)
        Array(graph['entry_points']).filter_map do |entry|
          (entry['definition_id'] || entry['node_id'] || entry['id'])&.to_s
        end
      end

      def validate_report!(report, label)
        raise Error, "#{label} must contain findings" unless report['findings'].is_a?(Array)

        report['findings'].each do |finding|
          raise Error, "#{label} findings must contain mappings" unless finding.is_a?(Hash)
          raise Error, "#{label} finding node must be a mapping" if finding.key?('node') && !finding['node'].is_a?(Hash)
        end

        graph = report['graph']
        raise Error, "#{label} must include a graph" unless graph.is_a?(Hash)

        %w[nodes edges entry_points resolutions].each do |collection|
          next unless graph.key?(collection)
          raise Error, "#{label} graph #{collection} must be an array" unless graph[collection].is_a?(Array)
          raise Error, "#{label} graph #{collection} must contain mappings" unless graph[collection].all?(Hash)
        end
        validate_graph_nodes!(graph['nodes'], label)
        validate_resolution_records!(graph['resolutions'], label)
        validate_graph_edges!(graph['edges'], label)
        validate_optional_mappings!(report, label)
      end

      def validate_graph_nodes!(nodes, label)
        Array(nodes).each do |node|
          identifier = node['definition_id']
          raise Error, "#{label} graph nodes require definition_id" unless identifier.is_a?(String) && !identifier.empty?
        end
      end

      def validate_resolution_records!(records, label)
        Array(records).each do |record|
          resolution = record['resolution'] || record
          raise Error, "#{label} graph resolutions must contain mappings" unless resolution.is_a?(Hash)

          targets = resolution['target_definition_ids']
          raise Error, "#{label} resolution targets must be an array" if targets && !targets.is_a?(Array)
        end
      end

      def validate_graph_edges!(edges, label)
        Array(edges).each do |edge|
          %w[caller_id callee_id].each do |field|
            value = edge[field]
            raise Error, "#{label} graph edges require #{field}" unless value.is_a?(String) && !value.empty?
          end

          %w[evidence_ids evidences].each do |field|
            next unless edge.key?(field)
            raise Error, "#{label} graph edge #{field} must be an array" unless edge[field].is_a?(Array)
          end
        end
      end

      def validate_optional_mappings!(report, label)
        %w[analysis_health diagnostics source_snapshot artifact_provenance].each do |field|
          next unless report.key?(field)
          raise Error, "#{label} #{field} must be a mapping" unless report[field].is_a?(Hash)
        end

        diagnostics = report['diagnostics']
        if diagnostics&.key?('unrooted_load_units')
          units = diagnostics['unrooted_load_units']
          raise Error, "#{label} unrooted_load_units must be a mapping" unless units.is_a?(Hash)
          raise Error, "#{label} unrooted_load_units.units must be an array" if
            units.key?('units') && !units['units'].is_a?(Array)
        end

        snapshot = report['source_snapshot']
        if snapshot&.key?('verification') && !snapshot['verification'].is_a?(Hash)
          raise Error, "#{label} source_snapshot.verification must be a mapping"
        end

        provenance = report['artifact_provenance']
        validate_provenance_inputs!(provenance['inputs'], label) if provenance&.key?('inputs')
      end

      def validate_provenance_inputs!(inputs, label)
        raise Error, "#{label} artifact_provenance.inputs must be a mapping" unless inputs.is_a?(Hash)

        scope = inputs['report_paths_sha256']
        if inputs.key?('report_paths_sha256') && !(scope.is_a?(String) && scope.match?(/\A[0-9a-f]{64}\z/))
          raise Error, "#{label} report_paths_sha256 must be a SHA-256 digest"
        end
        return unless inputs.key?('findings_partial') && ![true, false].include?(inputs['findings_partial'])

        raise Error, "#{label} findings_partial must be a boolean"
      end

      def report_comparability(base_configuration, head_configuration)
        reasons = []
        roots = [@base['root'], @head['root']].compact
        if roots.length != 2 || roots.any? { |root| !root.is_a?(String) || root.empty? }
          reasons << 'root_missing'
        elsif roots.uniq.length > 1
          reasons << 'root_mismatch'
        end
        configurations = [base_configuration, head_configuration]
        if configurations.any? { |configuration| !configuration.is_a?(String) || configuration.empty? || configuration == 'unavailable' }
          reasons << 'configuration_missing'
        elsif configurations.uniq.length > 1
          reasons << 'configuration_mismatch'
        end
        reasons << @finding_scope_reason if @finding_scope_reason
        { 'comparable' => reasons.empty?, 'reasons' => reasons }
      end

      def finding_scope_reason(base_inputs, head_inputs)
        if base_inputs['findings_partial'] || head_inputs['findings_partial']
          'partial_findings'
        elsif base_inputs['report_paths_sha256'] != head_inputs['report_paths_sha256']
          'report_scope_mismatch'
        end
      end

      def analysis_complete?(report)
        health = report['analysis_health']
        health.is_a?(Hash) && health['status'].to_s == 'complete'
      end

      def difference_ids(left, right)
        left_ids = Array(left).filter_map { |entry| entry['definition_id'] || entry['node_id'] || entry['id'] }
        right_ids = Array(right).filter_map { |entry| entry['definition_id'] || entry['node_id'] || entry['id'] }
        (left_ids - right_ids).sort
      end

      def load_unit_diff(base, head)
        before = Array(base.dig('diagnostics', 'unrooted_load_units', 'units'))
        after = Array(head.dig('diagnostics', 'unrooted_load_units', 'units'))
        (after - before).sort_by(&:to_s)
      end

      def dispatch_changes(base_graph, head_graph)
        statuses = lambda do |graph|
          Array(graph['resolutions']).to_h do |record|
            resolution = record['resolution'] || record
            [resolution['call_site_id'], resolution['status']]
          end
        end
        before = statuses.call(base_graph)
        after = statuses.call(head_graph)
        after.filter_map do |call_site_id, status|
          next unless %w[partial unknown].include?(status.to_s)
          next unless before[call_site_id].to_s == 'complete'

          { 'call_site_id' => call_site_id, 'from' => before[call_site_id], 'to' => status }
        end.sort_by { |change| change['call_site_id'].to_s }
      end

      def health_change(base, head)
        before = base.fetch('analysis_health', {}).fetch('status', 'unknown')
        after = head.fetch('analysis_health', {}).fetch('status', 'unknown')
        return {} if before == after

        { 'from' => before, 'to' => after }
      end

      def public_surface_changes(base_graph, head_graph)
        fields = lambda do |graph|
          Array(graph['nodes']).filter_map do |node|
            next unless %w[public protected].include?(node['visibility'].to_s)

            [node['definition_id'], { 'symbol_id' => node['symbol_id'], 'visibility' => node['visibility'] }]
          end.to_h
        end
        before = fields.call(base_graph)
        after = fields.call(head_graph)
        {
          'added' => (after.keys - before.keys).sort_by(&:to_s),
          'removed' => (before.keys - after.keys).sort_by(&:to_s),
          'visibility_changed' => (before.keys & after.keys).filter_map do |key|
            next if before[key] == after[key]

            { 'definition_id' => key, 'from' => before[key], 'to' => after[key] }
          end.sort_by { |change| change['definition_id'].to_s }
        }
      end

      def runtime_evidence_invalidated(base, head)
        before = base.dig('source_snapshot', 'verification', 'status')
        after = head.dig('source_snapshot', 'verification', 'status')
        return {} unless before == 'match' && after != 'match'

        { 'from' => before, 'to' => after }
      end

      def report_identity(report)
        report.dig('artifact_provenance', 'producer') || {}
      end

      def sort_key(finding)
        [finding['file'].to_s, finding['line'].to_i, finding['definition_id'].to_s]
      end
    end
  end
end
