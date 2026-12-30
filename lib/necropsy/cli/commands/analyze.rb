# frozen_string_literal: true

require_relative 'analysis_services'

module Necropsy
  class CLI
    module Commands
      class Analyze
        def initialize(analysis:, report_emitter:, health:)
          @analysis = analysis
          @report_emitter = report_emitter
          @health = health
        end

        def call(options:, arguments:)
          raise Error, "Unexpected analyze arguments: #{arguments.join(' ')}" unless arguments.empty?

          report = @analysis.call(options: options)
          @report_emitter.emit(report: report, options: options, min_confidence: options[:min_confidence])
          print_profile(report.performance_profile) if options[:profile] && !%i[json yaml yml ndjson].include?(options[:format])
          return 0 if @health.acceptable?(report: report, options: options, strict: false)

          CLI::HEALTH_FAILURE_STATUS
        end

        private

        def print_profile(profile)
          $stderr.printf("Analysis profile %.6fs across measured phases\n", profile.dig('totals', 'wall_time_seconds'))
          $stderr.printf("Scan cache: %<status>s\n", status: profile.fetch('scan_cache_status'))
          profile.fetch('phases').sort_by { |phase| -phase.fetch('wall_time_seconds') }.each do |phase|
            $stderr.printf("  %<time>.6fs %<name>s\n", time: phase.fetch('wall_time_seconds'), name: phase.fetch('name'))
          end
        end
      end
    end
  end
end
