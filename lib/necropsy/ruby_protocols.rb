# frozen_string_literal: true

module Necropsy
  module RubyProtocols
    CORE_ENUMERABLE_RECEIVERS = %w[Array Enumerator Hash Range Set].freeze
    CONTAINER_OWNERS = { 'array' => 'Array', 'hash' => 'Hash' }.freeze
    CONVERSION_TYPES = { 'to_a' => 'Array', 'to_ary' => 'Array', 'to_hash' => 'Hash', 'to_proc' => 'Proc' }.freeze
    ARGUMENT_METADATA = %w[
      arguments argument_value_facts keyword_value_facts keyword_string_value_facts argument_result_ids argument_element_reads
      forwarded_parameters forwarded_rest forwarded_keywords_except keyword_sources uncertain_keyword_writes unexpanded_positional_arguments
      non_symbol_keywords uncertain_keyword_splat uncertain_splat_result
    ].freeze
    ENUMERATOR_FACTORIES = %w[enum_for to_enum].freeze
    PASSIVE_ENUMERATOR_READS = %w[size inspect class object_id __id__ equal? frozen? nil? rewind feed respond_to?].to_set.freeze
    DELEGATING_ENUMERATOR_READS = %w[size inspect rewind].to_set.freeze
    FORWARDING_ENUMERATOR_READS = %w[each each_entry entries reverse_each to_a to_h].to_set.freeze
    ALWAYS_DEFERRED = %w[chain chunk chunk_while lazy slice_after slice_before slice_when].to_set.freeze
    ENUMERABLE_MESSAGES = (ALWAYS_DEFERRED | %w[
      all? any? collect collect_concat compact count cycle detect drop drop_while each_cons each_entry
      each_slice each_with_index each_with_object entries filter filter_map find find_all find_index
      first flat_map grep grep_v group_by include? inject map max max_by member? min min_by minmax
      minmax_by none? one? partition reduce reject reverse_each select sort sort_by sum take
      take_while tally to_a to_h to_set uniq zip
    ]).freeze
    ENUMERATOR_READS = (ENUMERABLE_MESSAGES | %w[
      each eager enum_for force next next_values peek peek_values to_enum with_index with_object
    ]).freeze
    COMPARABLE_MESSAGES = %w[< <= == > >= between? clamp].to_set.freeze
    DEFERRED_ENUMERATORS = %w[
      collect collect_concat cycle detect drop_while each each_cons each_entry each_slice
      each_with_index each_with_object filter filter_map find find_all flat_map group_by
      map max_by min_by minmax_by partition reject reverse_each select sort_by take_while with_index with_object
    ].to_set.freeze

    def self.deferred_enumerator?(site)
      return true if site.metadata['enumerator_methods'] || site.metadata['lazy_transform'] || ALWAYS_DEFERRED.include?(site.message)
      return false unless DEFERRED_ENUMERATORS.include?(site.message) || site.message == 'find_index'
      return false if site.message == 'find_index' && site.metadata.dig('arguments', 'positional_count') != 0

      %w[none nil].include?(site.metadata['block_kind'])
    end

    def self.core_container_owner(site)
      return site.receiver_name if site.receiver_kind == :instance && CORE_ENUMERABLE_RECEIVERS.include?(site.receiver_name)

      fact = site.metadata['receiver_value_fact']
      return unless fact.is_a?(Hash) && fact['kind'].to_s == 'container' && fact['exact'] == true

      CONTAINER_OWNERS[fact.dig('summary', 'type').to_s]
    end

    def self.owner(message)
      return 'Enumerable' if ENUMERABLE_MESSAGES.include?(message)
      return 'Symbol' if message == 'to_proc'

      'Comparable' if COMPARABLE_MESSAGES.include?(message)
    end
  end
end
