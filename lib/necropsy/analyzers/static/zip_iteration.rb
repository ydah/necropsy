# frozen_string_literal: true

require_relative 'protocol_sites'

module Necropsy
  module Analyzers
    module Static
      class ZipIteration
        include ProtocolSites

        Operand = Data.define(:receiver, :index, :iteration, :targets, :source)
        private_constant :Operand

        def initialize(graph, site, native:, state:, empty:, limit:)
          @graph = graph
          @site = site
          @array_zip = native == 'Array'
          @lazy_zip = native == 'Enumerator::Lazy' && RubyProtocols.deferred_enumerator?(site)
          @state = state
          @receiver_empty = empty
          @limit = limit
        end

        def expand(queue)
          @calls = []
          fallback = nil
          pending = []
          guarded = state == :escaped
          active_site = activation_site(site, state)
          read = !@lazy_zip || (state != :setup && !@receiver_empty)
          site.metadata.fetch('collection_argument_sizes').each_with_index do |size, index|
            break if size == false && (!@array_zip || !@receiver_empty)

            input = operand(active_site, index)
            unless input
              guarded = true
              fallback = :possible unless @array_zip
              next
            end

            conversion = if !@array_zip && fallback == :certain
                           :iterable
                         else
                           conversion_for(input, guarded || (!@array_zip && fallback == :possible))
                         end
            if conversion == :array && (@array_zip || fallback.nil?)
              pending << input if @lazy_zip && read
              next
            end

            if @array_zip && @receiver_empty
              guarded ||= conversion == :unknown
              next
            end

            # Enumerable stops checking to_ary at the first iterable and wraps the remaining raw operands.
            possible = guarded || conversion == :unknown || fallback == :possible
            needs_check = @array_zip || @lazy_zip || fallback.nil?
            available = needs_check ? iteration_availability(input, possible) : :available
            break if available == :missing && conversion == :iterable

            guarded = possible || available != :available
            fallback = guarded ? :possible : :certain unless @array_zip
            next unless read

            # A lazy fallback creates enumerators from the original arguments, including the converted prefix.
            pending << input
            pending.each { |operand| dispatch_iteration(queue, operand, guarded) }
            pending.clear
          end
          @calls
        end

        private

        attr_reader :graph, :site, :state, :limit

        def operand(active_site, index)
          offset = site.metadata['dynamic_dispatch'] ? 1 : 0
          receiver = [:collection_argument, index + offset]
          iteration = derived_protocol_site(active_site, 'each', receiver, index: index + 2)
          id = site.metadata.dig('collection_argument_source_ids', index.to_s)
          source = id && graph.unique_call_site(id)
          return if iteration.receiver_kind == :unknown && !source

          Operand.new(receiver, index + 2, iteration, targets_for(iteration), source)
        end

        def conversion_for(input, possible)
          if input.iteration.receiver_kind == :instance
            owners = input.iteration.metadata.fetch('receiver_candidates', [])
            return :array if owners.any? && owners.all? { |owner| array_type?(owner) }
          end
          return :iterable if input.iteration.receiver_kind == :unknown

          conversion = callback_for(input, 'to_ary', 0, possible: possible)
          targets = targets_for(conversion)
          converter = targets.select { |target| target.name == 'to_ary' }
          custom = availability_hooks(input, known: converter.any?, possible: possible)
          @calls << conversion if converter.any? && !custom
          @calls << conversion.with(metadata: conversion.metadata.merge('possible_iteration' => true)) if custom && targets.any?

          return custom ? :unknown : :iterable if converter.empty?
          return :unknown if custom

          results = converter.map { |target| graph.method_signatures.dig(target.graph_id, 'conversion_result') }.uniq
          return :array if results == ['array']
          return :iterable if results == ['nil']

          :unknown
        end

        def array_type?(owner)
          parents = Set.new
          while owner && parents.add?(owner)
            return true if owner == 'Array'

            owner = graph.class_info(owner)&.superclass
          end
          false
        end

        def iteration_availability(input, possible)
          each = input.iteration
          if each.receiver_kind == :unknown
            return input.source && graph.core_collection_operation(input.source) ? :available : :unknown
          end

          core = input.source || (each.receiver_kind == :instance && RubyProtocols::CORE_ENUMERABLE_RECEIVERS.include?(each.receiver_name))
          known = core || input.targets.any? { |target| target.name == 'each' && (@array_zip || target.visibility == :public) }
          return :unknown if availability_hooks(input, known: known, possible: possible)
          return :available if known

          :missing
        end

        def availability_hooks(input, known:, possible:)
          hook = callback_for(input, 'respond_to?', nil, possible: possible)
          custom = targets_for(hook).any? { |target| target.name == 'respond_to?' }
          @calls << hook if custom
          return custom if known

          missing = callback_for(input, 'respond_to_missing?', 2, possible: possible || custom)
          responds_to_missing = targets_for(missing).any? { |target| target.name == 'respond_to_missing?' }
          @calls << missing if responds_to_missing
          custom || responds_to_missing
        end

        def dispatch_iteration(queue, input, possible)
          unless @array_zip || input.iteration.receiver_kind == :unknown
            enum = callback_for(input, 'to_enum', @lazy_zip ? 0 : 1, possible: possible)
            lookup = graph.method_lookup(enum)
            targets = targets_for(enum, lookup).select { |target| target.name == 'to_enum' }
            if targets.any?
              @calls << enum
              return unless may_forward_iteration?(graph, lookup)

              possible = true
            elsif lookup.rejected_targets.any? { |target| target.reason == 'arity_mismatch' }
              return
            end
          end
          return if @receiver_empty

          if input.source
            queue << [input.source, possible ? :escaped : state, limit]
          elsif input.targets.any?
            metadata = input.iteration.metadata.merge('collection_argument' => true)
            metadata.delete('implicit_private_dispatch') unless @array_zip
            metadata['possible_iteration'] = true if possible
            @calls << input.iteration.with(metadata: metadata)
          end
        end

        def callback_for(input, message, arity, possible:)
          callback = derived_protocol_site(site, message, input.receiver, index: input.index)
          metadata = callback.metadata.merge('collection_argument' => true)
          metadata['possible_iteration'] = true if possible
          metadata['arguments'] = { 'complete' => true, 'positional_count' => arity, 'keywords' => [] } if arity
          callback.with(metadata: metadata)
        end

        def targets_for(call, lookup = graph.method_lookup(call))
          return [] if lookup.reason == 'constructor_result_unproven'

          call.test ? lookup.targets : lookup.targets.reject(&:test)
        end
      end
    end
  end
end
