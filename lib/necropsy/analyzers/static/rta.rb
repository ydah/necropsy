# frozen_string_literal: true

require 'digest'
require_relative '../../ruby_protocols'

module Necropsy
  module Analyzers
    module Static
      class RTA < Analyzer
        COMPARISON_MESSAGES = %w[sort sort_by max min minmax].freeze
        KERNEL_OUTPUT_MESSAGES = %w[print puts warn].freeze
        REFLECTION_HOOK_MESSAGES = %w[method public_method respond_to?].freeze
        ONE_TO_ONE_TRANSFORMS = %w[
          chain zip lazy eager collect map each each_entry each_with_index each_with_object with_index with_object
        ].to_set.freeze
        PROTOCOL_ARITIES = { 'to_s' => 0, '==' => 1, '<=>' => 1, 'respond_to_missing?' => 2 }.freeze

        attr_reader :pruning, :emit_redundant_edges

        def initialize(pruning: :rank_only, emit_redundant_edges: true)
          mode = pruning.to_s
          unless Configuration::RTA_PRUNING_MODES.include?(mode)
            raise Error, "RTA pruning must be one of: #{Configuration::RTA_PRUNING_MODES.join(', ')}"
          end

          @pruning = mode.to_sym
          @emit_redundant_edges = emit_redundant_edges == true
        end

        def with_pruning(mode, emit_redundant_edges: @emit_redundant_edges)
          self.class.new(pruning: mode, emit_redundant_edges: emit_redundant_edges)
        end

        def without_redundant_edges
          self.class.new(pruning: pruning, emit_redundant_edges: false)
        end

        def analyze(graph, _project)
          blockers = []
          sites = expanded_call_sites(graph, blockers: blockers)
          original_call_site_ids = graph.call_sites.to_set(&:call_site_id)
          derived_sites = sites.reject { |site| original_call_site_ids.include?(site.call_site_id) }
          instantiated_metadata = instantiated_classes_metadata(graph)
          resolutions = []
          edge_evidences = sites.flat_map do |site|
            targets = rta_candidates(graph, site)
            if site.metadata['possible_iteration'] && targets.any?
              scope = UnknownScope.new(scope_kind: :symbol, scope_value: targets.map(&:symbol_id).uniq.sort, match: :exact)
              resolutions << resolution_record(site, [], [], unknown_scope: scope)
              next []
            end

            site_edges = targets.filter_map do |candidate|
              # In rank-only mode CHA/name resolution already materialize the
              # same conservative edge. Keep the RTA resolution record, but
              # avoid allocating a duplicate evidence object for an edge that
              # cannot change reachability. Legacy pruning still emits every
              # candidate because reconciliation uses those edge identities.
              next if pruning == :rank_only && !emit_redundant_edges &&
                      graph.edge_present?(site.caller_id, candidate.graph_id, domain: site.test ? :test : :runtime)

              EdgeEvidence.new(
                caller_id: site.caller_id,
                callee_id: candidate.graph_id,
                evidence: evidence(
                  kind: :call_edge,
                  details: "RTA candidate at #{site.file}:#{site.line}",
                  metadata: site.to_h.merge(instantiated_metadata).merge('target_definition_id' => candidate.graph_id),
                  grade: :heuristic,
                  relation: :call_edge,
                  source: call_site_evidence_source(site).merge('target_definition_id' => candidate.graph_id),
                  scope: call_site_evidence_scope(site).merge('target_definition_id' => candidate.graph_id)
                )
              )
            end
            resolutions << resolution_record(site, targets, site_edges, unknown_scope: graph.residual_scope_for(site))
            site_edges
          end

          AnalyzerResult.new(
            edge_evidences: edge_evidences,
            alive_evidences: [],
            uncertainties: {},
            blockers: blockers,
            observation: { 'rta' => { 'pruning' => pruning.to_s, 'analyzed_sites' => sites.map(&:to_h) } },
            resolutions: resolutions,
            evidences: result_evidences(edge_evidences),
            derived_call_sites: derived_sites
          )
        end

        def profile
          description = if pruning == :legacy
                          'RTA pruning mode legacy removes static candidates without scanned construction evidence.'
                        else
                          'RTA pruning mode rank_only records constructed-class hints without removing static edges.'
                        end
          AnalyzerProfile.new(
            name: :rta,
            kind: :static,
            soundness: :partial,
            description: description,
            version: Necropsy::VERSION,
            assumptions: ['scanned_allocations', "pruning=#{pruning}"]
          )
        end

        def capabilities
          [:complete_resolution].freeze
        end

        def expanded_call_sites(graph, blockers: [])
          collection_sites, demands = collection_iterations(graph)
          sites = graph.call_sites.each_with_object([]) do |site, expanded|
            expanded << site
            next if site.metadata['derived_via'] == 'test_mixin'

            if site.metadata.key?('collection_argument_sizes')
              expanded.concat(collection_sites[site.call_site_id]) if collection_sites.key?(site.call_site_id)
            else
              demand = demands[site.call_site_id]
              iteration = demand ? activation_site(site, demand) : site
              if iteration.metadata['enumerator_methods']&.empty? && iteration_requested?(iteration) &&
                 graph.core_collection_operation(iteration) == 'Kernel'
                blockers << unknown_enumerator_target(graph, iteration)
              end
              expanded.concat(implicit_sites(iteration, graph: graph))
            end
          end
          sites.concat(graph.test_mixin_sites(sites) { |site| rta_candidates(graph, site) })
        end

        def implicit_sites(site, graph: nil)
          return [] if site.metadata['symbol_reference'] && site.metadata['original_message'] == 'respond_to?'
          return enumerator_calls(graph, site) if site.metadata['enumerator_methods']

          if graph && site.metadata['implicit_from'] && RubyProtocols::CONVERSION_TYPES.key?(site.message)
            hooks = conversion_hooks(graph, site)
            hooks.concat(declared_protocol_sites(graph, site, 'Enumerable', 'each')) if site.message == 'to_a'
            return hooks
          end

          summaries = []
          if enumerable_protocol?(site)
            if (possible = site.metadata['possible_collection_receiver'])
              kind, name, facts = receiver_from_fact(possible)
              site = site.with(receiver_kind: kind, receiver_name: name, metadata: site.metadata.merge(facts))
            end
            owner = RubyProtocols.core_container_owner(site)
            return declared_protocol_sites(graph, site, 'Enumerable', 'each') unless owner

            if graph&.class_info(owner)
              lookup = graph.method_lookup(site)
              return [derived_protocol_site(site, 'each', :same_receiver)] if lookup.reason == 'constructor_result_unproven'
              return [] if lookup.targets.any? { |target| target.name == site.message }
            end
            summaries << ['each', :core_container]
            summaries.concat(comparison_summaries(site)) if owner == 'Array'
          elsif RubyProtocols::COMPARABLE_MESSAGES.include?(site.message)
            return declared_protocol_sites(graph, site, 'Comparable', '<=>')
          elsif %w[!= ===].include?(site.message)
            owner = site.message == '!=' ? 'BasicObject' : 'Kernel'
            return declared_protocol_sites(graph, site, owner, '==').flat_map do |equality|
              [equality, *declared_protocol_sites(graph, equality, 'Comparable', '<=>')]
            end
          end
          summaries.concat(output_summaries(site)) if kernel_output_call?(site, graph)
          summaries << ['respond_to_missing?', :same_receiver] if reflection_hook_call?(site, graph)
          return summaries if summaries.empty?

          summaries.map.with_index do |(message, receiver), index|
            derived_protocol_site(site, message, receiver, index: index)
          end
        end

        def implicit_messages(site, graph: nil)
          implicit_sites(site, graph: graph).map(&:message)
        end

        private

        def conversion_hooks(graph, site)
          lookup = graph.method_lookup(site)
          names = ['respond_to?']
          unless %w[core_protocol core_enumerator].include?(lookup.reason) || lookup.targets.any? { |target| target.name == site.message }
            names << 'respond_to_missing?'
          end
          names.filter_map do |name|
            hook = derived_protocol_site(site, name, :same_receiver)
            hook if graph.method_lookup(hook).targets.any? { |target| target.name == name }
          end
        end

        def collection_iterations(graph)
          reopens = %w[Enumerator Enumerator::Lazy Enumerable].any? { |name| graph.class_info(name) }
          return [{}, {}] unless reopens || graph.call_sites.any? { |site| site.metadata.key?('collection_argument_sizes') }

          expanded = Hash.new { |hash, id| hash[id] = [] }
          demands = {}
          visited = {}
          queue = collection_queue(graph)
          until queue.empty?
            site, state, limit, arity = queue.pop
            key = [site.call_site_id, state, arity]
            limit ||= Float::INFINITY
            next if visited.fetch(key, 0) >= limit

            visited[key] = limit
            visit_collection_iteration(graph, queue, expanded, demands, site, state, limit, arity)
          end
          [expanded.transform_values { |sites| sites.sort_by { |site| site.metadata['possible_iteration'] ? 1 : 0 }.uniq(&:call_site_id) },
           demands]
        end

        def collection_queue(graph)
          consumed = []
          escaped = []
          graph.call_sites.each do |site|
            deferred = RubyProtocols.deferred_enumerator?(site)
            if site.metadata.key?('collection_argument_sizes')
              consumed << [site, :consumed] unless deferred
              consumed << [site, :setup] if deferred && site.message == 'zip'
              escapes = site.metadata['enumerator_escaped'] || site.metadata['enumerator_consumption_unknown'] ||
                        (deferred && !graph.core_collection_operation(site))
              escaped << [site, :escaped] if escapes
            end
            next if deferred || !site.metadata['receiver_call_site_id']

            source = graph.unique_call_site(site.metadata['receiver_call_site_id'])
            next unless source

            unless graph.core_collection_operation(site)
              escaped << [source, :escaped] if may_forward_iteration?(graph, graph.method_lookup(site))
              next
            end
            next if site.metadata['empty_iteration']

            limit = site.metadata['collection_iteration_limit']
            limit ||= 1 if site.message == 'first' && site.metadata.dig('arguments', 'positional_count')&.zero?
            consumed << [source, :consumed, limit, forwarded_arity(site)]
          end
          consumed.sort_by! { |_, _, limit| limit || Float::INFINITY }
          escaped.concat(consumed)
        end

        def forwarded_arity(site, extra = 0)
          return extra unless %w[each each_entry entries reverse_each to_a to_h].include?(site.message)

          arguments = site.metadata['arguments']
          return :unknown if extra == :unknown || !arguments&.fetch('complete', false)

          extra.to_i + arguments.fetch('positional_count') + (arguments['keywords']&.any? ? 1 : 0)
        end

        def visit_collection_iteration(graph, queue, expanded, demands, site, state, limit, arity)
          return if site.metadata['empty_iteration']

          id = site.call_site_id
          parent = graph.unique_call_site(site.metadata['receiver_call_site_id']) if site.metadata['receiver_call_site_id']
          native = graph.core_collection_operation(site)
          unless native
            return if state == :setup

            if site.metadata['possible_collection_receiver']
              if site.metadata.key?('collection_argument_sizes')
                expanded[id].concat(implicit_sites(site, graph: graph))
              else
                demands[id] = :escaped
              end
            end
            # A custom operation can return, store or yield a deferred input without calling any methods.
            site.metadata['collection_argument_source_ids']&.each_value do |source_id|
              source = graph.unique_call_site(source_id)
              queue << [source, :escaped] if source
            end
            return unless site.receiver_kind == :unknown || may_forward_iteration?(graph, graph.method_lookup(site))

            queue << [parent, :escaped] if parent
            return unless site.metadata.key?('collection_argument_sizes')

            append_collection_arguments(graph, queue, expanded[id], activation_site(site, :escaped), :escaped, native, Float::INFINITY, nil)
            return
          end

          if site.message == 'zip' && site.metadata.key?('collection_argument_sizes')
            size = site.metadata['collection_receiver_size'] || parent&.metadata&.fetch('collection_receiver_size', nil)
            append_zip_arguments(graph, queue, expanded[id], site, native, state, size&.zero?, limit)
            return if state == :setup

            expanded[id].concat(implicit_sites(activation_site(site, state), graph: graph)) unless native == 'Array'
            return if size&.zero?
          elsif site.metadata.key?('collection_argument_sizes')
            iteration = activation_site(site, state, arity)
            input_state = chain_input_state(graph, expanded[id], iteration, native, arity, state)
            return unless input_state

            if state != input_state
              state = input_state
              iteration = activation_site(site, state, arity)
              limit = Float::INFINITY
            end

            expanded[id].concat(implicit_sites(iteration, graph: graph))
            append_collection_arguments(graph, queue, expanded[id], iteration, state, native, limit, arity)
          elsif state == :consumed || !demands.key?(id)
            demands[id] = state
          end
          return unless parent

          parent_limit = if site.message == 'take' && site.metadata['collection_iteration_limit']
                           [limit, site.metadata['collection_iteration_limit']].min
                         elsif ONE_TO_ONE_TRANSFORMS.include?(site.message)
                           limit
                         end
          queue << [parent, state, parent_limit, forwarded_arity(site, arity)]
        end

        def may_forward_iteration?(graph, lookup)
          lookup.targets.any? do |target|
            target.defined_via == :alias_method || graph.method_signatures.dig(target.graph_id, 'uses_self') ||
              graph.call_sites_for_caller(target.graph_id).any?
          end
        end

        def chain_input_state(graph, expanded, site, native, arity, state)
          override = derived_protocol_site(site, 'each', :collection_result, index: 1)
          lookup = graph.method_lookup(override)
          if lookup.reason != 'core_enumerator'
            expanded << override
            return :escaped if may_forward_iteration?(graph, lookup)

            return
          end

          return if arity.is_a?(Integer) && arity.positive? && %w[Array Hash].include?(native)

          state
        end

        def append_zip_arguments(graph, queue, expanded, site, native, state, empty, limit)
          array = native == 'Array'
          lazy = native == 'Enumerator::Lazy' && RubyProtocols.deferred_enumerator?(site)
          offset = site.metadata['dynamic_dispatch'] ? 1 : 0
          fallback = nil
          pending = []
          guarded = state == :escaped
          active_site = activation_site(site, state)
          read = !lazy || (state != :setup && !empty)
          site.metadata.fetch('collection_argument_sizes').each_with_index do |size, index|
            argument = [:collection_argument, index + offset]
            each = derived_protocol_site(active_site, 'each', argument, index: index + 2)
            id = site.metadata.dig('collection_argument_source_ids', index.to_s)
            source = id && graph.unique_call_site(id)
            break if size == false && (!array || !empty)

            if each.receiver_kind == :unknown && !source
              guarded = true
              fallback = :possible unless array
              next
            end

            each_targets = zip_targets(graph, each)
            conversion = if !array && fallback == :certain
                           :iterable
                         else
                           zip_conversion(graph, expanded, site, argument, index, each, guarded || (!array && fallback == :possible))
                         end
            operand = [argument, index, each, each_targets, source]
            if conversion == :array && (array || fallback.nil?)
              pending << operand if lazy && read
              next
            end

            if array && empty
              guarded ||= conversion == :unknown
              next
            end

            # Enumerable stops checking to_ary at the first iterable and wraps the remaining raw operands.
            needs_check = array || lazy || fallback.nil?
            available = if needs_check
                          zip_iteration_availability(graph, expanded, site, argument, index, each, each_targets, array, source,
                                                     guarded || conversion == :unknown || fallback == :possible)
                        else
                          :available
                        end
            break if available == :missing && conversion == :iterable

            possible = guarded || conversion == :unknown || available != :available || fallback == :possible
            guarded ||= possible
            fallback = possible ? :possible : :certain unless array
            next unless read

            # A lazy fallback creates enumerators from the original arguments, including the converted prefix.
            pending << operand
            pending.each do |input|
              zip_dispatch_iteration(graph, queue, expanded, site, *input, array, lazy, state, empty, possible, limit)
            end
            pending.clear
          end
        end

        def zip_conversion(graph, expanded, site, argument, index, each, possible)
          if each.receiver_kind == :instance
            owners = each.metadata.fetch('receiver_candidates', [])
            return :array if owners.any? && owners.all? { |owner| zip_array_type?(graph, owner) }
          end
          return :iterable if each.receiver_kind == :unknown

          conversion = zip_callback(site, 'to_ary', argument, index, 0, possible: possible)
          targets = zip_targets(graph, conversion)
          converter = targets.select { |target| target.name == 'to_ary' }
          custom = zip_availability_hooks(graph, expanded, site, argument, index, known: converter.any?, possible: possible)
          expanded << conversion if converter.any? && !custom
          expanded << conversion.with(metadata: conversion.metadata.merge('possible_iteration' => true)) if custom && targets.any?

          return custom ? :unknown : :iterable if converter.empty?
          return :unknown if custom

          results = converter.map { |target| graph.method_signatures.dig(target.graph_id, 'conversion_result') }.uniq
          return :array if results == ['array']
          return :iterable if results == ['nil']

          :unknown
        end

        def zip_array_type?(graph, owner)
          parents = Set.new
          while owner && parents.add?(owner)
            return true if owner == 'Array'

            owner = graph.class_info(owner)&.superclass
          end
          false
        end

        def zip_iteration_availability(graph, expanded, site, argument, index, each, each_targets, array, source, possible)
          methods = each_targets.select { |target| target.name == 'each' && (array || target.visibility == :public) }
          core = source || (each.receiver_kind == :instance && RubyProtocols::CORE_ENUMERABLE_RECEIVERS.include?(each.receiver_name))
          if each.receiver_kind == :unknown
            return source && graph.core_collection_operation(source) ? :available : :unknown
          end

          custom = zip_availability_hooks(graph, expanded, site, argument, index, known: core || methods.any?, possible: possible)
          return :unknown if custom
          return :available if core || methods.any?

          :missing
        end

        def zip_availability_hooks(graph, expanded, site, argument, index, known:, possible:)
          hook = zip_callback(site, 'respond_to?', argument, index, nil, possible: possible)
          custom = zip_targets(graph, hook).any? { |target| target.name == 'respond_to?' }
          expanded << hook if custom
          return custom if known

          missing = zip_callback(site, 'respond_to_missing?', argument, index, 2, possible: possible || custom)
          responds_to_missing = zip_targets(graph, missing).any? { |target| target.name == 'respond_to_missing?' }
          expanded << missing if responds_to_missing
          custom || responds_to_missing
        end

        def zip_dispatch_iteration(graph, queue, expanded, site, argument, index, each, each_targets, source, array, lazy, state, empty, possible,
                                   limit)
          possible ||= state == :escaped
          unless array || each.receiver_kind == :unknown
            enum = zip_callback(site, 'to_enum', argument, index, lazy ? 0 : 1, possible: possible)
            lookup = graph.method_lookup(enum)
            targets = zip_targets(graph, enum, lookup).select { |target| target.name == 'to_enum' }
            if targets.any?
              expanded << enum
              return unless may_forward_iteration?(graph, lookup)

              possible = true
            elsif lookup.rejected_targets.any? { |target| target.reason == 'arity_mismatch' }
              return
            end
          end
          return if empty

          if source
            queue << [source, possible ? :escaped : state, limit]
          elsif each_targets.any?
            metadata = each.metadata.merge('collection_argument' => true)
            metadata.delete('implicit_private_dispatch') unless array
            metadata['possible_iteration'] = true if possible
            expanded << each.with(metadata: metadata)
          end
        end

        def zip_callback(site, message, argument, index, arity, possible:)
          callback = derived_protocol_site(site, message, argument, index: index + 2)
          metadata = callback.metadata.merge('collection_argument' => true)
          metadata['possible_iteration'] = true if possible
          metadata['arguments'] = { 'complete' => true, 'positional_count' => arity, 'keywords' => [] } if arity
          callback.with(metadata: metadata)
        end

        def zip_targets(graph, site, lookup = graph.method_lookup(site))
          return [] if lookup.reason == 'constructor_result_unproven'

          site.test ? lookup.targets : lookup.targets.reject(&:test)
        end

        def append_collection_arguments(graph, queue, expanded, site, state, native, limit, arity)
          offset = site.metadata['dynamic_dispatch'] ? 1 : 0
          sizes = site.metadata.fetch('collection_argument_sizes')
          remaining = site.message == 'chain' ? limit - site.metadata.fetch('collection_receiver_size', 0) : limit
          return if remaining <= 0

          sizes.each_with_index do |size, index|
            break if native && size == false

            id = site.metadata.dig('collection_argument_source_ids', index.to_s)
            if id
              next unless native

              source = graph.unique_call_site(id)
              queue << [source, state, remaining, arity] if source
            else
              each = derived_protocol_site(site, 'each', [:collection_argument, index + offset], index: index + 2)
              container = each.metadata['core_container']
              instance = each.receiver_kind == :instance && (!container || (site.message == 'chain' && graph.class_info(each.receiver_name)))
              expanded << collection_argument_dispatch(each, site, native) if instance || each.receiver_kind == :constant
            end
            remaining -= size if site.message == 'chain' && size
            break if remaining <= 0
          end
        end

        def collection_argument_dispatch(each, site, native)
          metadata = each.metadata.merge('collection_argument' => true)
          metadata.delete('implicit_private_dispatch') unless native == 'Array' && site.message == 'zip'
          each.with(metadata: metadata)
        end

        def activation_site(site, state, arity = nil)
          metadata = site.metadata.merge('enumerator_consumed' => state == :consumed, "enumerator_#{state}" => true)
          metadata['chain_arity'] = arity if site.message == 'chain' && arity && arity != 0
          site.with(metadata: metadata)
        end

        def declared_protocol_sites(graph, site, protocol, message)
          return [] unless graph

          graph.core_protocol_sites(site, protocol).map.with_index do |receiver, index|
            derived_protocol_site(receiver, message, :same_receiver, index: index)
          end
        end

        def derived_protocol_site(site, message, receiver, index: 0)
          receiver_kind, receiver_name, receiver_metadata = protocol_receiver(site, receiver)
          receiver_label = protocol_receiver_label(receiver)
          discriminator = "#{receiver_label}:#{index}" if index.positive?
          discriminator = "#{receiver_label}:#{index}:#{site.metadata['chain_arity']}" if site.metadata['chain_arity']
          CallSite.new(
            call_site_id: CallSiteIdentity.derived_id(
              parent_call_site_id: site.call_site_id,
              derivation: :rta_implicit,
              caller_definition_id: site.caller_id,
              message: message,
              discriminator: discriminator
            ),
            caller_id: site.caller_id,
            message: message,
            receiver_kind: receiver_kind,
            receiver_name: receiver_name,
            file: site.file,
            line: site.line,
            test: site.test,
            dynamic: false,
            metadata: receiver_metadata.merge(
              'implicit_from' => site.message,
              'implicit_private_dispatch' => true,
              'protocol_receiver' => receiver_label,
              'derived_from_call_site_id' => site.call_site_id,
              'derived_via' => 'rta_implicit'
            ).tap do |metadata|
              uncertain = metadata.dig('receiver_value_fact', 'origin') == 'possible_collection_input'
              if message == 'each' && (uncertain || (site.metadata['enumerator_escaped'] && !site.metadata['enumerator_consumed']))
                metadata['possible_iteration'] = true
              end
              if (arity = PROTOCOL_ARITIES[message])
                metadata['arguments'] = { 'complete' => true, 'positional_count' => arity, 'keywords' => [] }
              elsif message == 'each' && site.metadata['arguments']
                metadata['arguments'] = iteration_arguments(site)
              end
            end
          )
        end

        def iteration_arguments(site)
          arguments = site.metadata.fetch('arguments')
          case site.message
          when 'chain'
            arity = site.metadata.fetch('chain_arity', 0)
            { 'complete' => arity != :unknown, 'positional_count' => arity == :unknown ? 0 : arity, 'keywords' => [] }
          when 'entries', 'reverse_each', 'to_a'
            arguments
          when 'each_entry', 'each_with_index', 'to_h'
            return arguments unless arguments['complete'] && arguments['keywords']&.any?

            arguments.merge('positional_count' => arguments.fetch('positional_count') + 1, 'keywords' => [])
          else
            { 'complete' => true, 'positional_count' => 0, 'keywords' => [] }
          end
        end

        def protocol_receiver(site, receiver)
          if receiver == :core_container
            owner = RubyProtocols.core_container_owner(site)
            return [:instance, owner, { 'receiver_candidates' => [owner], 'core_container' => true }]
          end

          if receiver == :same_receiver
            metadata = site.metadata.slice('receiver_candidates', 'receiver_value_fact', 'flow_unknown_receiver', 'flow_unknown_origin',
                                           'core_container')
            return [site.receiver_kind, site.receiver_name, metadata]
          end

          return [:instance, 'Enumerator::Chain', { 'receiver_call_site_id' => site.call_site_id }] if receiver == :collection_result

          argument_index = receiver[1] if receiver.is_a?(Array) && %i[argument collection_argument].include?(receiver.first)
          if argument_index
            facts = site.metadata['collection_argument_facts'] if receiver.first == :collection_argument
            fact = (facts || site.metadata['argument_value_facts'])&.[](argument_index)
          end
          fact = site.metadata.dig('receiver_value_fact', 'summary', 'element_fact') if receiver == :element_receiver
          if receiver.is_a?(Array) && receiver.first == :collection_argument && fact&.fetch('kind', nil) == 'container'
            owner = RubyProtocols::CONTAINER_OWNERS[fact.dig('summary', 'type')]
            return [:instance, owner, { 'receiver_candidates' => [owner], 'core_container' => true }] if owner
          end
          return receiver_from_fact(fact) if fact

          [:unknown, nil, { 'receiver_candidates' => [] }]
        end

        def receiver_from_fact(fact)
          return [:unknown, nil, { 'receiver_candidates' => [] }] unless fact.is_a?(Hash)

          kind = { 'instance_types' => :instance, 'class_object' => :constant }[fact['kind'].to_s]
          return [:unknown, nil, { 'receiver_candidates' => [] }] unless kind && fact['exact'] == true

          values = Array(fact['values']).map(&:to_s).reject(&:empty?).uniq.sort
          return [:unknown, nil, { 'receiver_candidates' => [] }] if values.empty?

          [kind, values.first, { 'receiver_candidates' => values, 'receiver_value_fact' => fact }]
        end

        def unknown_enumerator_target(graph, site)
          kind = site.receiver_kind
          if %i[implicit self].include?(kind)
            kind = graph.nodes.exact(site.caller_id)&.kind == :instance_method ? :instance : :constant
          end
          Blocker.new(
            kind: :dynamic_dispatch, source: :rta, suggested_action: :review_receiver_flow,
            scope_kind: :owner, scope_value: graph.residual_scope_for(site).scope_value,
            reason: "#{site.message} selects an iteration method at runtime",
            metadata: call_site_evidence_source(site).merge(
              'caller_domain' => site.test ? 'test' : 'runtime', 'caller_id' => site.caller_id,
              'receiver_kind' => kind.to_s, 'original_message' => site.message
            )
          )
        end

        def enumerator_factory(graph, site)
          owner = graph.core_collection_operation(site)
          return site if owner == 'Kernel'
          return if owner

          native = graph.core_protocol_sites(site, 'Kernel').first
          return native if native

          lookup = graph.method_lookup(site)
          if lookup.reason == 'constructor_result_unproven' ||
             (lookup.reason == 'unknown_receiver' && site.metadata['enumerator_methods'] != ['each'])
            return activation_site(site, :escaped)
          end

          forwarded = lookup.targets.flat_map do |target|
            graph.call_sites_for_caller(target.graph_id).filter_map do |call|
              next unless call.receiver_kind == :super && call.message == site.message

              call.metadata['zsuper'] ? site.metadata['enumerator_methods'] : call.metadata['forwarded_enumerator_methods']
            end
          end
          return if forwarded.empty?

          factory = activation_site(site, :escaped)
          factory.metadata['enumerator_methods'] = forwarded.flatten.uniq
          factory
        end

        def enumerator_calls(graph, source)
          return [] unless graph && iteration_requested?(source)

          site = enumerator_factory(graph, source)
          return [] unless site

          container = RubyProtocols.core_container_owner(site)
          site.metadata.fetch('enumerator_methods').flat_map do |message|
            next [] if message == 'each' && container && !graph.class_info(container)

            call = derived_protocol_site(site, message, :same_receiver)
            call.metadata['arguments'] = site.metadata['enumerator_reader_arguments'] || site.metadata.fetch('enumerator_arguments')
            call.metadata['block_kind'] = 'literal'
            if site.metadata['enumerator_escaped'] && !site.metadata['enumerator_consumed']
              call.metadata['possible_iteration'] = true
              call.metadata['enumerator_escaped'] = true
            end
            [call, *implicit_sites(call, graph: graph)]
          end
        end

        def enumerable_protocol?(site)
          return false if site.metadata['empty_iteration'] || !RubyProtocols::ENUMERABLE_MESSAGES.include?(site.message)

          iteration_requested?(site) || !RubyProtocols.deferred_enumerator?(site)
        end

        def iteration_requested?(site)
          site.metadata['enumerator_consumed'] || site.metadata['enumerator_consumption_unknown'] ||
            site.metadata['enumerator_escaped']
        end

        def comparison_protocol?(site)
          return false unless COMPARISON_MESSAGES.include?(site.message)

          !site.metadata.key?('block_kind') || %w[none nil dynamic].include?(site.metadata['block_kind'])
        end

        def comparison_summaries(site)
          if site.message == 'sort_by'
            return [] if %w[none nil].include?(site.metadata['block_kind'])

            return [['<=>', :block_result_receiver]]
          end

          comparison_protocol?(site) ? [['<=>', :element_receiver]] : []
        end

        def output_summaries(site)
          facts = Array(site.metadata['argument_value_facts'])
          count = [facts.length, site.metadata.dig('arguments', 'positional_count').to_i].max
          count = 1 if count.zero? && !site.metadata.key?('arguments')
          count.times.map { |index| ['to_s', [:argument, index]] }
        end

        def protocol_receiver_label(receiver)
          return 'same_receiver' if receiver == :core_container
          return 'first_argument' if receiver == [:argument, 0]
          return "argument_#{receiver[1]}" if receiver.is_a?(Array) && %i[argument collection_argument].include?(receiver.first)

          receiver.to_s
        end

        def kernel_output_call?(site, graph)
          return false unless KERNEL_OUTPUT_MESSAGES.include?(site.message)
          return false unless %i[implicit self].include?(site.receiver_kind)
          return true unless graph

          graph.method_lookup(site).targets.empty?
        end

        def reflection_hook_call?(site, graph)
          return false unless REFLECTION_HOOK_MESSAGES.include?(site.message)
          return true unless graph

          graph.cha_method_lookup(site).targets.none? { |target| target.name == site.message }
        end

        def rta_candidates(graph, site)
          lookup = graph.cha_method_lookup(site)
          candidates = lookup.targets
          candidates = candidates.reject(&:test) if site.metadata['collection_argument'] && !site.test
          return candidates if site.direct_lookup? || site.receiver_kind == :super

          candidates = fallback_candidates(graph, site) if candidates.empty? && !lookup.complete?
          graph.retain_rta_candidates(candidates, site)
        end

        def fallback_candidates(graph, site)
          domain = site.test ? :test : :runtime
          return graph.candidate_nodes(site.message, domain: domain) if site.receiver_kind == :unknown
          return [] unless graph.ambiguous_resolution?

          graph.ambiguous_fallback_candidates(site.message, domain: domain)
        end

        # A full allocation list in every RTA evidence record makes evidence
        # identity canonicalization quadratic for a repository with many
        # scanned constructors. Keep the complete list for small fixtures
        # (preserving the existing diagnostic shape), and use a deterministic
        # bounded sample plus digest for larger projects.
        def instantiated_classes_metadata(graph)
          classes = graph.instantiated_classes.to_a.sort
          return { 'instantiated_classes' => classes } if classes.length <= 64

          {
            'instantiated_classes' => classes.first(16),
            'instantiated_classes_count' => classes.length,
            'instantiated_classes_truncated' => true,
            'instantiated_classes_sha256' => Digest::SHA256.hexdigest(classes.join("\0"))
          }
        end
      end
    end
  end
end
