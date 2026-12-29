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
          sites = expanded_call_sites(graph)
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

        def expanded_call_sites(graph)
          sites = graph.call_sites.each_with_object([]) do |site, expanded|
            expanded << site
            expanded.concat(implicit_sites(site, graph: graph)) unless site.metadata['derived_via'] == 'test_mixin'
          end
          sites.concat(graph.test_mixin_sites(sites) { |site| rta_candidates(graph, site) })
        end

        def implicit_sites(site, graph: nil)
          return [] if site.metadata['symbol_reference'] && site.metadata['original_message'] == 'respond_to?'

          summaries = []
          if enumerable_protocol?(site)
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

        def declared_protocol_sites(graph, site, protocol, message)
          return [] unless graph

          graph.core_protocol_sites(site, protocol).map.with_index do |receiver, index|
            derived_protocol_site(receiver, message, :same_receiver, index: index)
          end
        end

        def derived_protocol_site(site, message, receiver, index: 0)
          receiver_kind, receiver_name, receiver_metadata = protocol_receiver(site, receiver)
          receiver_label = protocol_receiver_label(receiver)
          CallSite.new(
            call_site_id: CallSiteIdentity.derived_id(
              parent_call_site_id: site.call_site_id,
              derivation: :rta_implicit,
              caller_definition_id: site.caller_id,
              message: message,
              discriminator: index.positive? ? "#{receiver_label}:#{index}" : nil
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
              if message == 'each' && site.metadata['enumerator_escaped'] && !site.metadata['enumerator_consumed']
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
            metadata = site.metadata.slice('receiver_candidates', 'receiver_value_fact', 'flow_unknown_receiver', 'flow_unknown_origin')
            return [site.receiver_kind, site.receiver_name, metadata]
          end

          argument_index = receiver[1] if receiver.is_a?(Array) && receiver.first == :argument
          fact = Array(site.metadata['argument_value_facts'])[argument_index] if argument_index
          fact = site.metadata.dig('receiver_value_fact', 'summary', 'element_fact') if receiver == :element_receiver
          return receiver_from_fact(fact) if fact

          [:unknown, nil, { 'receiver_candidates' => [] }]
        end

        def receiver_from_fact(fact)
          return [:unknown, nil, { 'receiver_candidates' => [] }] unless fact.is_a?(Hash)
          return [:unknown, nil, { 'receiver_candidates' => [] }] unless fact['kind'].to_s == 'instance_types'
          return [:unknown, nil, { 'receiver_candidates' => [] }] unless fact['exact'] == true

          values = Array(fact['values']).map(&:to_s).reject(&:empty?).uniq.sort
          return [:unknown, nil, { 'receiver_candidates' => [] }] if values.empty?

          [:instance, values.first, { 'receiver_candidates' => values, 'receiver_value_fact' => fact }]
        end

        def enumerable_protocol?(site)
          return false if site.metadata['empty_iteration'] || !RubyProtocols::ENUMERABLE_MESSAGES.include?(site.message)

          site.metadata['enumerator_consumed'] || site.metadata['enumerator_consumption_unknown'] ||
            site.metadata['enumerator_escaped'] || !RubyProtocols.deferred_enumerator?(site)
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
          return "argument_#{receiver[1]}" if receiver.is_a?(Array) && receiver.first == :argument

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
