# frozen_string_literal: true

require 'prism'

module Necropsy
  module EmbeddedRuby
    TAG_PATTERN = /<%(?!%)(={1,2}|-|\#)?(.*?)[-=]?(?<!%)%>/m

    module_function

    def extract(source)
      cursor = 0
      output = +''
      source.to_enum(:scan, TAG_PATTERN).each do
        match = Regexp.last_match
        output << blank(source[cursor...match.begin(0)])
        kind, code = match.captures
        output << (kind == '#' ? blank(code) : "#{strip_ruby_comments(code.gsub('%%>', '%>'))};")
        cursor = match.end(0)
      end
      output << blank(source[cursor..])
      output
    end

    def tag_open?(line, continuing:)
      line.scan(/<%(?!%)|(?<!%)%>/) { |delimiter| continuing = delimiter == '<%' }
      continuing
    end

    def call_names(source)
      result = Prism.parse(extract(source))
      return Set.new if result.failure?

      names = Set.new
      pending = [result.value]
      until pending.empty?
        node = pending.pop
        names << node.name.to_s if node.is_a?(Prism::CallNode) && node.name
        pending.concat(node.child_nodes.compact)
      end
      names
    end

    def blank(source)
      source.tr("^\n", ' ')
    end
    private_class_method :blank

    def strip_ruby_comments(source)
      return source unless source.include?('#') || source.include?('=begin')

      output = source.b
      Prism.parse(source).comments.reverse_each do |comment|
        location = comment.location
        output.bytesplice(location.start_offset, location.end_offset - location.start_offset, blank(location.slice.b))
      end
      output.force_encoding(source.encoding)
    end
    private_class_method :strip_ruby_comments
  end
end
