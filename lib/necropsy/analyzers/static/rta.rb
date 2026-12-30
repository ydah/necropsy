# frozen_string_literal: true

require 'digest'
require_relative 'protocol_sites'
require_relative 'zip_iteration'

module Necropsy
  module Analyzers
    module Static
      class RTA < Analyzer
        include ProtocolSites

        COMPARISON_MESSAGES = %w[sort sort_by max min minmax].freeze
        KERNEL_OUTPUT_MESSAGES = %w[print puts warn].freeze
        REFLECTION_HOOK_MESSAGES = %w[method public_method respond_to?].freeze
        ONE_TO_ONE_TRANSFORMS = %w[
          chain zip lazy eager collect map each each_entry each_with_index each_with_object with_index with_object
        ].to_set.freeze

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
            if (site.metadata['possible_iteration'] || site.metadata['possible_conversion']) && targets.any?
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
            status = :complete if site.metadata['physical_target_definition_id'] && targets.any?
            resolutions << resolution_record(site, targets, site_edges, status: status, unknown_scope: graph.residual_scope_for(site))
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
              each_iteration(graph, site, demands[site.call_site_id]) do |iteration|
                if iteration.metadata['enumerator_methods']&.empty? && iteration_requested?(iteration) &&
                   graph.core_collection_operation(iteration)
                  blockers << unknown_enumerator_target(graph, iteration)
                end
                expanded.concat(implicit_sites(iteration, graph: graph))
              end
            end
          end
          sites.concat(forwarded_block_conversions(graph))
          sites.concat(graph.test_mixin_sites(sites) { |site| rta_candidates(graph, site) })
        end

        def implicit_sites(site, graph: nil)
          return [] if site.metadata['symbol_reference'] && site.metadata['original_message'] == 'respond_to?'
          return enumerator_calls(graph, site) if site.metadata['enumerator_methods']
          return kernel_collection_calls(graph, site) if graph && %w[Array Hash].include?(site.message)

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

        def kernel_collection_calls(graph, site)
          arguments = site.metadata['arguments']
          return [] unless arguments && arguments['positional_count'] == 1 && arguments['keywords'].empty?

          index = site.metadata['dynamic_dispatch'] ? 1 : 0
          fact = site.metadata.dig('argument_value_facts', index)
          kind, _, metadata = receiver_from_fact(fact)
          return [] if kind == :unknown || !native_kernel_collection?(graph, site)

          metadata.fetch('receiver_candidates').flat_map.with_index do |owner, position|
            next [] if kind == :instance && native_type?(graph, owner, site.message)

            # Each branch may have a different to_ary result and therefore a different fallback.
            input = site.with(metadata: site.metadata.merge('argument_value_facts' => [fact.merge('values' => [owner])]))
            kernel_collection_argument(graph, input, position)
          end
        end

        def native_kernel_collection?(graph, site)
          case site.receiver_kind
          when :constant
            return false unless site.receiver_name == 'Kernel'

            return graph.definitions_for("Kernel.#{site.message}").none? { |target| site.test || !target.test }
          when :instance, :unknown
            return %w[send __send__].include?(site.metadata['original_message']) && graph.core_protocol_sites(site, 'Kernel').any?
          when :implicit, :self
            return false if site.metadata['original_message'] == 'public_send'
            return graph.core_protocol_sites(site.with(receiver_kind: :instance, receiver_name: 'Object'), 'Kernel').any? unless site.receiver_name
            return graph.core_protocol_sites(site, 'Kernel').any? if graph.nodes.exact(site.caller_id)&.kind == :instance_method
          else
            return false
          end

          lookup = graph.method_lookup(site)
          lookup.targets.none? { |target| target.name == site.message } && lookup.rejected_targets.empty?
        end

        def kernel_collection_argument(graph, site, index)
          message = site.message == 'Array' ? 'to_ary' : 'to_hash'
          conversion = derived_protocol_site(site, message, [:argument, 0], index: index)
          lookup = graph.method_lookup(conversion)
          return [] if lookup.reason == 'constructor_result_unproven'

          targets = site.test ? lookup.targets : lookup.targets.reject(&:test)
          calls = conversion_hooks(graph, conversion)
          custom = calls.any?
          conversion.metadata['possible_conversion'] = true if custom
          calls << conversion if targets.any?
          return calls if message == 'to_hash' || lookup.rejected_targets.any? { |target| target.reason == 'arity_mismatch' }

          results = targets.map { |target| graph.method_signatures.dig(target.graph_id, 'conversion_result') }.uniq
          return calls if !custom && results == ['array']

          fallback = derived_protocol_site(site, 'to_a', [:argument, 0], index: index)
          callbacks = [fallback, *implicit_sites(fallback, graph: graph)].select do |callback|
            result = graph.method_lookup(callback)
            result.reason == 'core_protocol' || result.targets.any? { |target| callback.test || !target.test }
          end
          callbacks.each { |call| call.metadata['possible_conversion'] = true } if custom || (!results.empty? && results != ['nil'])
          calls.concat(callbacks)
        end

        def forwarded_block_conversions(graph)
          names = graph.method_signatures.filter_map do |id, signature|
            graph.nodes.exact(id)&.name if signature['block_conversions']
          end
          names.uniq.flat_map do |name|
            graph.call_sites_for_message(name).flat_map do |site|
              next [] unless site.metadata['argument_value_facts']

              positions = rta_candidates(graph, site).flat_map { |node| graph.method_signatures.dig(node.graph_id, 'block_conversions') || [] }
              positions.uniq.flat_map { |index| block_conversion(graph, site, index) }
            end
          end
        end

        def block_conversion(graph, site, position)
          index = site.metadata['dynamic_dispatch'] ? position + 1 : position
          conversion = derived_protocol_site(site, 'to_proc', [:argument, index], index: index + 1)
          return [] if conversion.receiver_kind == :unknown

          if conversion.receiver_kind == :instance
            owners = conversion.metadata['receiver_candidates']
            return [] if owners.all? { |owner| native_type?(graph, owner, 'Proc') }
          end

          [conversion, *conversion_hooks(graph, conversion)]
        end

        def conversion_hooks(graph, site)
          lookup = graph.method_lookup(site)
          names = site.message == 'to_proc' ? [] : ['respond_to?']
          unless %w[core_protocol core_enumerator].include?(lookup.reason) || lookup.targets.any? { |target| target.name == site.message }
            names << 'respond_to_missing?'
          end
          names.filter_map do |name|
            hook = derived_protocol_site(site, name, :same_receiver)
            hook if graph.method_lookup(hook).targets.any? { |target| target.name == name }
          end
        end

        def each_iteration(graph, site, demands)
          return demands.each { |arity, state| yield activation_site(site, state, arity) } if demands
          return if site.metadata['enumerator_methods'] && site.metadata['receiver_call_site_id'] && graph.core_collection_operation(site)

          yield site
        end

        def collection_iterations(graph)
          reopens = %w[Enumerator Enumerator::Lazy Enumerable].any? { |name| graph.class_info(name) }
          return [{}, {}] unless reopens || graph.call_sites.any? do |site|
            site.metadata.key?('collection_argument_sizes') || site.metadata['enumerator_methods']
          end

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
            next unless site.metadata.key?('collection_argument_sizes') || site.metadata['enumerator_methods'] ||
                        site.metadata['receiver_call_site_id']

            deferred = RubyProtocols.deferred_enumerator?(site)
            if site.metadata.key?('collection_argument_sizes')
              consumed << [site, :consumed] unless deferred
              consumed << [site, :setup] if deferred && site.message == 'zip'
              escapes = site.metadata['enumerator_escaped'] || site.metadata['enumerator_consumption_unknown'] ||
                        (deferred && !graph.core_collection_operation(site))
              escaped << [site, :escaped] if escapes
            elsif site.metadata['enumerator_methods'] &&
                  (site.metadata['enumerator_escaped'] || site.metadata['enumerator_consumption_unknown'])
              escaped << [site, :escaped, nil, :unknown]
            end
            next if deferred || !site.metadata['receiver_call_site_id']

            source = graph.unique_call_site(site.metadata['receiver_call_site_id'])
            next unless source

            unless graph.core_collection_operation(site)
              escaped << [source, :escaped, nil, :unknown] if may_forward_iteration?(graph, graph.method_lookup(site))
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
          return extra unless RubyProtocols::FORWARDING_ENUMERATOR_READS.include?(site.message)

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
                demands[id] ||= { unknown: :escaped }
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

          if site.metadata['enumerator_methods']
            record_factory_demand(demands, id, state, arity)
            visit_factory_readers(graph, queue, site, parent, state, limit, arity) if parent
            return
          end

          if site.message == 'zip' && site.metadata.key?('collection_argument_sizes')
            size = site.metadata['collection_receiver_size'] || parent&.metadata&.fetch('collection_receiver_size', nil)
            zip = ZipIteration.new(graph, site, native: native, state: state, empty: size&.zero?, limit: limit)
            expanded[id].concat(zip.expand(queue))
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
            demands[id] = { nil => state }
          end
          return unless parent

          parent_limit = if site.message == 'take' && site.metadata['collection_iteration_limit']
                           [limit, site.metadata['collection_iteration_limit']].min
                         elsif ONE_TO_ONE_TRANSFORMS.include?(site.message)
                           limit
                         end
          queue << [parent, state, parent_limit, forwarded_arity(site, arity)]
        end

        def record_factory_demand(demands, id, state, arity)
          iterations = demands[id] ||= {}
          arity ||= 0
          iterations[arity] = state if state == :consumed || !iterations.key?(arity)
        end

        def visit_factory_readers(graph, queue, site, parent, state, limit, arity)
          messages = site.metadata.fetch('enumerator_methods')
          queue << [parent, :escaped, nil, :unknown] if messages.empty?

          messages.each do |message|
            reader = enumerator_reader(site, message, arity)
            override = enumerator_test_override(graph, reader)
            queue << [parent, :escaped, nil, :unknown] if override && may_forward_iteration?(graph, graph.method_lookup(override))
            lookup = graph.method_lookup(reader)
            unless lookup.reason == 'core_enumerator'
              queue << [parent, :escaped, nil, :unknown] if may_forward_iteration?(graph, lookup)
              next
            end
            next if RubyProtocols::PASSIVE_ENUMERATOR_READS.include?(message) ||
                    RubyProtocols::ENUMERATOR_FACTORIES.include?(message) || RubyProtocols.deferred_enumerator?(reader) ||
                    message == 'eager'

            unless RubyProtocols::ENUMERATOR_READS.include?(message)
              queue << [parent, :escaped, nil, :unknown]
              next
            end

            input_limit = reader.metadata['collection_iteration_limit']
            input_limit = limit if ONE_TO_ONE_TRANSFORMS.include?(message)
            input_limit = 1 if message == 'first' && reader.metadata.dig('arguments', 'positional_count').zero?
            queue << [parent, state, input_limit, forwarded_arity(reader)]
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
          return site if owner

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
          factory.metadata.delete('enumerator_limit')
          factory
        end

        def enumerator_calls(graph, source)
          return [] unless graph && iteration_requested?(source)

          site = enumerator_factory(graph, source)
          return [] unless site

          container = RubyProtocols.core_container_owner(site)
          site.metadata.fetch('enumerator_methods').flat_map do |message|
            next [] if message == 'each' && container && !graph.class_info(container)

            call = enumerator_reader(site, message, site.metadata['enumerator_reader_arity'])
            if site.metadata['enumerator_escaped'] && !site.metadata['enumerator_consumed']
              call.metadata['possible_iteration'] = true
              call.metadata['enumerator_escaped'] = true
            end
            unless site.metadata['receiver_call_site_id']
              implicit = implicit_sites(call, graph: graph)
              next [call, *implicit]
            end

            lookup = graph.method_lookup(call)
            next [call] unless lookup.reason == 'core_enumerator'

            delegated = delegated_enumerator_reads(graph, site, message)
            delegated.unshift(call) if enumerator_test_override(graph, call)
            delegated
          end
        end

        def enumerator_test_override(graph, reader)
          graph.test_mixin_sites([reader]) { |site| graph.method_lookup(site).targets }.first
        end

        def enumerator_reader(site, message, arity)
          call = derived_protocol_site(site, message, :same_receiver)
          if (source_id = site.metadata['receiver_call_site_id'])
            call.metadata['receiver_call_site_id'] = source_id
            call.metadata['enumerator_factory_reader'] = true
          end
          arguments = site.metadata.fetch('enumerator_arguments')
          call.metadata['arguments'] = enumerator_arguments(arguments, arity)
          call.metadata['block_kind'] = 'literal'
          if %w[first take].include?(message) && (limit = site.metadata['enumerator_limit'])
            call.metadata['collection_iteration_limit'] = limit
            call.metadata['empty_iteration'] = true unless limit.positive?
          end
          call
        end

        def delegated_enumerator_reads(graph, factory, message)
          return [] unless RubyProtocols::DELEGATING_ENUMERATOR_READS.include?(message)
          return [] if graph.candidate_nodes(message, domain: factory.test ? :test : :runtime).empty?

          seen = Set.new
          callbacks = []
          pending = [factory.metadata.fetch('receiver_call_site_id')]
          while (id = pending.pop)
            next unless seen.add?(id)

            source = graph.unique_call_site(id)
            next unless source
            next if message == 'size' && source.metadata['enumerator_methods']

            parent_id = source.metadata['receiver_call_site_id']
            pending << parent_id if parent_id
            callbacks << [source, :same_receiver, parent_id]
            next unless source.message == 'chain' && source.metadata['collection_argument_sizes']

            offset = source.metadata['dynamic_dispatch'] ? 1 : 0
            source.metadata.fetch('collection_argument_sizes').each_index do |index|
              argument_id = source.metadata.dig('collection_argument_source_ids', index.to_s)
              if argument_id
                pending << argument_id
              else
                callbacks << [source, [:collection_argument, index + offset], nil]
              end
            end
          end

          callbacks.filter_map.with_index(1) do |(source, receiver, parent_id), index|
            call = derived_protocol_site(factory, message, receiver, index: index, receiver_site: source)
            call.metadata['receiver_call_site_id'] = parent_id if parent_id
            call.metadata['arguments'] = { 'complete' => true, 'keywords' => [], 'positional_count' => 0 }
            call.metadata['possible_iteration'] = true
            call if graph.method_lookup(call).targets.any? { |target| target.name == message }
          end
        end

        def enumerator_arguments(arguments, arity)
          return arguments.merge('complete' => false) if arity == :unknown
          return arguments if arity.to_i.zero?

          # Extra arguments turn the original keyword hash into a positional argument.
          count = arity + arguments.fetch('positional_count') + (arguments['keywords'].empty? ? 0 : 1)
          arguments.merge('positional_count' => count, 'keywords' => [])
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
