# frozen_string_literal: true

require 'json'
require_relative '../ndjson_report'

module Necropsy
  module Reporters
    class Ndjson
      def initialize(report)
        @report = report
      end

      def each
        return enum_for(__method__) unless block_given?

        yield record('report', report.to_h(include_graph: false))
        graph = report.graph
        graph.nodes.each_value { |node| yield record('node', node.to_h) }
        graph.call_sites.each { |site| yield record('call_site', site.to_h) }
        graph.each_edge { |edge| yield record('edge', edge.to_h) }
        graph.each_edge_relation { |relation| yield record('edge_relation', relation.to_h) }
        graph.evidence_records.each { |evidence| yield record('evidence', evidence.to_h) }
        graph.entry_points.each { |entry| yield record('entry_point', entry.to_h) }
        graph.class_infos.each_value { |info| yield record('class_info', info.to_h) }
        graph.profiles.each { |profile| yield record('profile', profile.to_h) }
        graph.resolution_records.each { |resolution| yield record('resolution', resolution.to_h) }
        graph.blockers.each { |blocker| yield record('blocker', blocker.to_h) }
        graph.source_errors.each { |error| yield record('source_error', error.to_h) }
        yield record('graph_metadata', graph_metadata(graph))
      end

      private

      attr_reader :report

      def graph_metadata(graph)
        metadata = {
          'edge_projection' => 'conservative',
          'instantiated_classes' => graph.instantiated_classes.to_a.sort,
          'file_statuses' => graph.file_statuses.transform_values(&:to_s),
          'source_domains' => graph.source_domains.transform_values(&:to_s),
          'scope_diagnostics' => graph.scope_diagnostics,
          'observation' => graph.observation
        }
        collisions = graph.evidence_collisions
        conflicts = graph.resolution_conflicts
        metadata['evidence_collisions'] = collisions unless collisions.empty?
        metadata['resolution_conflicts'] = conflicts unless conflicts.empty?
        metadata
      end

      def record(record_type, data)
        JSON.generate('schema' => NdjsonReport::SCHEMA, 'record' => record_type, 'data' => data)
      end
    end
  end
end
