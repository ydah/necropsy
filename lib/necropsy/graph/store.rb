# frozen_string_literal: true

module Necropsy
  module Graph
    class Store
      attr_reader :nodes, :physical_edges, :incoming_edges, :profiles, :dynamic_alive, :uncertainties

      def initialize(uncertainties: {})
        @nodes = DefinitionIndex.new
        @physical_edges = {}
        @incoming_edges = {}
        @entry_points = []
        @entry_points_by_definition = Hash.new([].freeze)
        @profiles = []
        @dynamic_alive = {}
        @uncertainties = uncertainties.to_h do |node_id, messages|
          [node_id, Array(messages).dup]
        end
      end

      def entry_points
        # A caller can mutate the live array without updating the index.
        @entry_points_by_definition.replace({}) if @entry_points_by_definition.default
        @entry_points
      end

      def add_entry_point(entry)
        candidates = @entry_points_by_definition[entry.definition_id]
        return if (candidates || @entry_points).include?(entry)

        @entry_points << entry
        @entry_points_by_definition[entry.definition_id] = [*candidates, entry].freeze if candidates
      end

      def duplicate_with(memo)
        return memo.fetch(self) if memo.key?(self)

        copy = dup
        memo[self] = copy
        instance_variables.each do |name|
          value = instance_variable_get(name)
          # Candidate arrays are frozen, so a transaction only needs its own lookup table.
          copied_value = name == :@entry_points_by_definition ? value.dup : yield(value, memo)
          copy.instance_variable_set(name, copied_value)
        end
        copy
      end
    end
  end
end
