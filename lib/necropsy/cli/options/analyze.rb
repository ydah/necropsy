# frozen_string_literal: true

require_relative 'analysis'

module Necropsy
  class CLI
    module Options
      class Analyze < Analysis
        private

        def define_options
          super
          parser.on('--profile', 'Include phase timings and scan cache status in JSON, YAML and NDJSON or print them to stderr') do
            options[:profile] = true
          end
        end
      end
    end
  end
end
