# frozen_string_literal: true

require 'json'

module Necropsy
  module NdjsonReport
    PREFIX = 'necropsy.graph.ndjson.'
    SCHEMA = "#{PREFIX}v1".freeze
    GRAPH_KEYS = {
      'node' => 'nodes', 'call_site' => 'call_sites', 'edge' => 'edges', 'edge_relation' => 'edge_relations',
      'evidence' => 'evidence_records', 'entry_point' => 'entry_points', 'class_info' => 'class_infos',
      'profile' => 'profiles', 'resolution' => 'resolutions', 'blocker' => 'blockers', 'source_error' => 'source_errors'
    }.freeze

    module_function

    def header(line)
      return unless line.include?(PREFIX)

      record = JSON.parse(line)
      record if record.is_a?(Hash) && record['schema'].to_s.start_with?(PREFIX)
    rescue JSON::ParserError
      nil
    end

    def read(header, io, graph_fields)
      type, report = parse_record(header, 1)
      raise ArgumentError, 'NDJSON must start with a report without a graph' unless type == 'report' && !report.key?('graph')

      graph = graph_fields.to_h { |key| [key, []] }
      counts = Hash.new(0)
      io.each_line do |line|
        type, data = parse_record(JSON.parse(line), io.lineno)
        if type == 'graph_metadata'
          raise ArgumentError, 'NDJSON contains data after graph_metadata' unless io.eof?

          validate_counts!(report, counts)
          return report.merge('graph' => graph)
        end

        key = GRAPH_KEYS[type]
        raise ArgumentError, "Unexpected NDJSON record on line #{io.lineno}" unless key

        counts[key] += 1
        graph[key]&.push(data)
      end
      raise ArgumentError, 'NDJSON is missing graph_metadata'
    rescue JSON::ParserError
      raise ArgumentError, "Invalid NDJSON syntax on line #{io.lineno}"
    end

    def validate_counts!(report, counts)
      summary = report['summary']
      raise ArgumentError, 'NDJSON requires a summary and findings' unless summary.is_a?(Hash) && report['findings'].is_a?(Array)

      counts['findings'] = report['findings'].size
      %w[nodes edges entry_points findings].each do |field|
        raise ArgumentError, "NDJSON #{field} count differs from summary" unless summary[field] == counts[field]
      end
    end

    def parse_record(record, number)
      unless record.is_a?(Hash) && record['schema'] == SCHEMA && record['data'].is_a?(Hash)
        raise ArgumentError, "Invalid NDJSON record on line #{number}"
      end

      [record['record'], record['data']]
    end
  end
end
