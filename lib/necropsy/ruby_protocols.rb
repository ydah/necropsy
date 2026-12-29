# frozen_string_literal: true

module Necropsy
  module RubyProtocols
    ENUMERABLE_MESSAGES = %w[
      all? any? collect collect_concat compact count cycle detect drop drop_while each_cons each_entry
      each_slice each_with_index each_with_object entries filter filter_map find find_all find_index
      first flat_map grep grep_v group_by include? inject map max max_by member? min min_by minmax
      minmax_by none? one? partition reduce reject reverse_each select sort sort_by sum take
      take_while tally to_a to_h to_set uniq zip
    ].to_set.freeze
    COMPARABLE_MESSAGES = %w[< <= == > >= between? clamp].to_set.freeze
    DEFERRED_ENUMERATORS = %w[
      collect collect_concat cycle detect drop_while each_cons each_entry each_slice
      each_with_index each_with_object filter filter_map find find_all flat_map group_by
      map max_by min_by minmax_by partition reject reverse_each select sort_by take_while
    ].to_set.freeze

    def self.deferred_enumerator?(site)
      return false unless DEFERRED_ENUMERATORS.include?(site.message) || site.message == 'find_index'
      return false if site.message == 'find_index' && site.metadata.dig('arguments', 'positional_count') != 0

      %w[none nil].include?(site.metadata['block_kind'])
    end

    def self.owner(message)
      return 'Enumerable' if ENUMERABLE_MESSAGES.include?(message)

      'Comparable' if COMPARABLE_MESSAGES.include?(message)
    end
  end
end
