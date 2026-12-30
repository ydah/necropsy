# frozen_string_literal: true

module Necropsy
  module Analyzers
    module Static
      module Conversions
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
            kernel_collection_argument(graph, site, fact.merge('values' => [owner]), position)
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

        def kernel_collection_argument(graph, site, fact, index)
          message = site.message == 'Array' ? 'to_ary' : 'to_hash'
          conversion = derived_protocol_site(site, message, [:argument, 0], index: index, receiver_fact: fact)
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

          fallback = derived_protocol_site(site, 'to_a', [:argument, 0], index: index, receiver_fact: fact)
          callbacks = [fallback, *implicit_sites(fallback, graph: graph)].select do |callback|
            result = graph.method_lookup(callback)
            result.reason == 'core_protocol' || result.targets.any? { |target| callback.test || !target.test }
          end
          callbacks.each { |call| call.metadata['possible_conversion'] = true } if custom || (!results.empty? && results != ['nil'])
          calls.concat(callbacks)
        end

        def forwarded_block_conversions(graph)
          pending = []
          graph.method_signatures.each do |id, signature|
            signature['block_conversions']&.each { |slot| pending << [id, slot] }
          end
          return [] if pending.empty?

          callers = conversion_callers(graph)
          seen = Set.new
          inputs = {}
          pending.each do |request|
            next unless seen.add?(request)

            id, slot = request
            target = graph.nodes.exact(id)
            next unless target

            callers[target.name].fetch(id, []).each do |site|
              if site.metadata['alias_method'] || site.metadata['zsuper']
                pending << [site.caller_id, slot]
                next
              end

              receiver, fact, source = block_operand(site, slot)
              pending << [site.caller_id, source] if source
              (inputs[site.call_site_id] ||= [site, []]).last << [receiver, fact] if fact
            end
          end
          inputs.values.flat_map do |site, operands|
            operands.uniq.flat_map.with_index { |(receiver, fact), index| block_conversion(graph, site, receiver, fact, index) }
          end
        end

        def conversion_callers(graph)
          reflected = {}
          %w[call [] === bind_call].each do |message|
            graph.call_sites_for_message(message).each do |site|
              fact = site.metadata['receiver_value_fact']
              next unless fact&.dig('summary', 'reflection_kind')

              fact.fetch('values').each { |name| (reflected[name] ||= []) << site }
            end
          end

          Hash.new do |cache, name|
            callers = {}
            (graph.call_sites_for_message(name) + reflected.fetch(name, [])).each do |site|
              next if site.metadata['symbol_reference']
              next unless site.metadata['arguments'] || site.metadata['alias_method']

              conversion_targets(graph, site).each { |target| (callers[target.graph_id] ||= []) << site }
            end
            cache[name] = callers
          end
        end

        def conversion_targets(graph, site)
          targets = rta_candidates(graph, site)
          return targets unless targets.size > 1 && graph.nodes.exact(site.caller_id)&.file_root?
          return targets if site.metadata['receiver_value_fact']&.dig('kind') == 'callable_set'

          targets.group_by(&:symbol_id).values.flat_map do |definitions|
            ordered = definitions.all? do |definition|
              definition.defined_via == :def && definition.file == site.file && definition.end_line < site.line &&
                !graph.method_signatures.dig(definition.graph_id, 'conditional_definition')
            end
            next definitions unless ordered

            latest = definitions.map(&:line).max
            definitions.select { |definition| definition.line == latest }
          end
        end

        def block_operand(site, slot)
          position = slot.fetch('position')
          arguments = site.metadata.fetch('arguments')
          if position.is_a?(String)
            index = position
            receiver = "keyword_#{position}"
            supplied = arguments.fetch('keywords').include?(position)
            fact = site.metadata.dig('keyword_value_facts', position)
          else
            bound_receiver = site.metadata['unbound_receiver'] && site.message == 'bind_call' ? 1 : 0
            count = arguments.fetch('positional_count') - bound_receiver
            position += count if position.negative?
            supplied = position >= 0 && position < count - slot.fetch('trailing', 0)
            index = position + bound_receiver + (site.metadata['dynamic_dispatch'] ? 1 : 0)
            receiver = [:argument, index]
            fact = site.metadata.dig('argument_value_facts', index) if supplied
          end
          if supplied
            source = site.metadata['forwarded_parameters']&.[](index.to_s)
          else
            fact = slot['default']
          end
          if slot['possible']
            fact = fact.merge('origin' => 'possible_collection_input') if fact
            source = source.merge('possible' => true) if source
          end
          [receiver, fact, source]
        end

        def block_conversion(graph, site, receiver, fact, index)
          conversion = derived_protocol_site(site, 'to_proc', receiver, index: index + 1, receiver_fact: fact)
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
      end
    end
  end
end
