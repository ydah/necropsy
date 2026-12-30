# frozen_string_literal: true

require_relative '../../ruby_protocols'

module Necropsy
  module Analyzers
    module Static
      module ProtocolSites
        PROTOCOL_ARITIES = {
          'to_s' => 0, 'to_str' => 0, 'to_proc' => 0, 'to_ary' => 0, 'to_a' => 0, 'to_hash' => 0,
          '==' => 1, '<=>' => 1, 'respond_to_missing?' => 2
        }.freeze

        private

        def native_type?(graph, owner, type)
          parents = Set.new
          while owner && parents.add?(owner)
            return true if owner == type

            owner = graph.class_info(owner)&.superclass
          end
          false
        end

        def may_forward_iteration?(graph, lookup)
          lookup.targets.any? do |target|
            target.defined_via == :alias_method || graph.method_signatures.dig(target.graph_id, 'uses_self') ||
              graph.call_sites_for_caller(target.graph_id).any?
          end
        end

        def activation_site(site, state, arity = nil)
          metadata = site.metadata.merge('enumerator_consumed' => state == :consumed, "enumerator_#{state}" => true)
          metadata['chain_arity'] = arity if site.message == 'chain' && arity && arity != 0
          metadata['enumerator_reader_arity'] = arity if site.metadata['enumerator_methods'] && arity && arity != 0
          site.with(metadata: metadata)
        end

        def declared_protocol_sites(graph, site, protocol, message)
          return [] unless graph

          graph.core_protocol_sites(site, protocol).map.with_index do |receiver, index|
            derived_protocol_site(receiver, message, :same_receiver, index: index)
          end
        end

        def derived_protocol_site(site, message, receiver, index: 0, receiver_site: site, receiver_fact: nil)
          receiver_kind, receiver_name, receiver_metadata = protocol_receiver(receiver_site, receiver, receiver_fact)
          receiver_label = protocol_receiver_label(receiver)
          discriminator = "#{receiver_label}:#{index}" if index.positive?
          arity = site.metadata['chain_arity'] || site.metadata['enumerator_reader_arity']
          discriminator = "#{receiver_label}:#{index}:#{arity}" if arity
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
              metadata['possible_conversion'] = true if uncertain && message != 'each'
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

        def protocol_receiver(site, receiver, fact = nil)
          return receiver_from_fact(fact) if fact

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
          fact = site.metadata['argument_value_facts']&.[](argument_index) if argument_index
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

        def protocol_receiver_label(receiver)
          return 'same_receiver' if receiver == :core_container
          return 'first_argument' if receiver == [:argument, 0]
          return "argument_#{receiver[1]}" if receiver.is_a?(Array) && %i[argument collection_argument].include?(receiver.first)

          receiver.to_s
        end
      end
    end
  end
end
