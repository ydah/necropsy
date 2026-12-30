# frozen_string_literal: true

require 'json'
require 'yaml'
require_relative 'ndjson_report'

module Necropsy
  module ArtifactLoader
    module_function

    def load(path, label: 'Artifact', graph_fields: nil)
      File.open(File.expand_path(path)) do |io|
        return parse(io.read) unless graph_fields

        first = io.gets.to_s
        header = NdjsonReport.header(first)
        return NdjsonReport.read(header, io, graph_fields) if header

        parse(io.eof? ? first : io.read.prepend(first))
      end
    rescue SystemCallError, ArgumentError, TypeError, Psych::Exception => e
      raise Error, "Could not read #{label.downcase} #{path}: #{e.message}"
    end

    def parse(contents)
      JSON.parse(contents)
    rescue JSON::ParserError
      YAML.safe_load(contents, aliases: false)
    end

    def load_mapping(path, label: 'Artifact', graph_fields: nil)
      value = load(path, label: label, graph_fields: graph_fields)
      return value if value.is_a?(Hash)

      raise Error, "#{label} must contain a mapping"
    end
  end
end
