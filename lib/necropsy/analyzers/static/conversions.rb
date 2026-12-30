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
          fact = site.metadata.dig('argument_value_facts', index) || argument_result(graph, site, index)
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

        def argument_result(graph, site, index)
          id = site.metadata['argument_result_ids']&.[](index.to_s)
          conversion_result(graph, graph.unique_call_site(id)) if id
        end

        def conversion_result(graph, site)
          return unless site

          targets = conversion_targets(graph, site)
          results = targets.map do |target|
            signature = graph.method_signatures[target.graph_id]
            if signature&.fetch('relative_constructor_return', false) && site.receiver_kind == :constant
              ValueFact.instance_types([site.receiver_name]).to_h
            else
              signature&.fetch('conversion_return', nil)
            end
          end.uniq
          return results.first if results.one?

          values = results.compact
          return unless values.any? && values.map { |fact| fact.fetch('kind') }.uniq.one?

          values.first.merge('values' => values.flat_map { |fact| fact.fetch('values') }.uniq.sort, 'origin' => 'possible_collection_input')
        end

        def result_block_conversions(graph, site)
          fact = conversion_result(graph, site)
          return [] unless fact

          fact = fact.merge('origin' => 'possible_collection_input') if site.metadata['convert_block_result'] == 'possible'
          block_conversion(graph, site, :return_value, fact, 0)
        end

        def forwarded_block_conversions(graph)
          pending = []
          graph.method_signatures.each do |id, signature|
            signature['block_conversions']&.each { |slot| pending << [id, slot] }
          end
          return [] if pending.empty?

          callers = conversion_callers(graph)
          position_limit = nil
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

              each_block_operand(graph, callers, site, slot, graph.method_signatures[id]) do |origin, receiver, fact, source|
                if source && origin.metadata['forwarded_rest'] && source['position'].is_a?(Integer)
                  # Recursive forwarding can shift a slot beyond every concrete call in the project.
                  position_limit ||= graph.call_sites.lazy.map { |call| call.metadata.dig('arguments', 'positional_count').to_i }.max + 1
                  next if source['position'].abs > position_limit || source.fetch('trailing', 0) > position_limit
                end
                pending << [origin.caller_id, source] if source
                (inputs[origin.call_site_id] ||= [origin, []]).last << [receiver, fact] if fact
              end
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

        def each_block_operand(graph, callers, site, slot, signature, &block)
          rest = site.metadata['forwarded_rest']
          origins = rest_origins(graph, callers, site) if rest && slot['position'].is_a?(Integer)
          return each_block_binding(graph, site, slot, signature, &block) unless origins

          origins.each do |origin|
            size = origin.metadata.dig('arguments', 'positional_count') - rest.fetch('leading') - rest.fetch('trailing')
            receiver, fact, source = block_operand(graph, site, slot, signature, [size, 0].max)
            if source
              each_block_binding(graph, origin, source, &block)
            elsif fact
              yield origin, receiver, fact
            end
          end
        end

        def rest_origins(graph, callers, site)
          wrapper = graph.nodes.exact(site.caller_id)
          incoming = callers[wrapper.name][site.caller_id] if wrapper
          return unless incoming
          return unless incoming.all? do |call|
            arguments = call.metadata['arguments']
            arguments&.fetch('complete', false) && arguments.fetch('keywords').empty? && !call.metadata['unbound_receiver']
          end
          return if graph.entry_points.any? { |entry| entry.definition_id == wrapper.graph_id || entry.node_id == wrapper.symbol_id }

          incoming
        end

        def each_block_binding(graph, site, slot, signature = nil)
          operand = block_operand(graph, site, slot, signature)
          yield site, *operand if operand

          original = site.metadata['unexpanded_positional_arguments']
          return unless original && slot.fetch('position').is_a?(Integer)

          metadata = site.metadata.except('argument_value_facts', 'argument_result_ids', 'forwarded_parameters', 'forwarded_rest').merge(original)
          fallback = block_operand(graph, site.with(metadata: metadata), slot, signature)
          return unless fallback && fallback != operand

          receiver, fact, source = fallback
          yield site, receiver, fact&.merge('origin' => 'possible_collection_input'), source&.merge('possible' => true)
        end

        def block_operand(graph, site, slot, signature = nil, rest_size = nil)
          position = slot.fetch('position')
          if position.is_a?(String)
            index = position
            receiver = "keyword_#{position}"
            supplied = site.metadata.dig('arguments', 'keywords').include?(position)
            fact = site.metadata.dig('keyword_value_facts', position) || argument_result(graph, site, position)
            excluded = site.metadata['forwarded_keywords_except']
            return [nil, nil, supplied ? slot.merge('default' => fact) : slot] if excluded && !excluded.include?(position)
          else
            index = positional_input(site, slot, signature, rest_size)
            return unless index

            if index.is_a?(Hash)
              return [nil, nil, slot['possible'] ? index.merge('possible' => true) : index]
            end

            supplied = index != :default
            receiver = [:argument, supplied ? index : position]
            fact = site.metadata.dig('argument_value_facts', index) || argument_result(graph, site, index) if supplied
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

        def positional_input(site, slot, signature, rest_size)
          position = slot.fetch('position')
          bound_receiver = site.metadata['unbound_receiver'] && site.message == 'bind_call' ? 1 : 0
          offset = bound_receiver + (site.metadata['dynamic_dispatch'] ? 1 : 0)
          arguments = site.metadata.fetch('arguments')
          count = arguments.fetch('positional_count') - bound_receiver
          rest = site.metadata['forwarded_rest']
          if rest_size
            count += rest.fetch('indices').length * (rest_size - 1)
            known = signature&.fetch('complete', false) && arguments.fetch('keywords').empty? && bound_receiver.zero?
            return if known && !(signature.fetch('minimum_positionals')..signature['maximum_positionals']).cover?(count)
          elsif rest
            leading = rest.fetch('indices').first - offset
            trailing = count - leading - 1
            maximum = signature['maximum_positionals'] if signature&.fetch('complete', false)
            position -= maximum if position >= 0 && maximum && position >= maximum - trailing
            return rest_slot(site, slot, position, leading, trailing) if position >= leading || (position.negative? && -position > trailing)
          end
          position += count if position.negative?
          return :default unless position >= slot.fetch('leading', 0) && position < count - slot.fetch('trailing', 0)

          index = position + offset
          return index unless rest_size

          rest.fetch('indices').each do |start|
            break if index < start
            return { 'position' => rest.fetch('leading') + index - start } if index < start + rest_size

            index -= rest_size - 1
          end
          index
        end

        def rest_slot(site, slot, position, leading, trailing)
          rest = site.metadata.fetch('forwarded_rest')
          if position.negative?
            source = slot.merge('position' => position + trailing - rest.fetch('trailing'), 'leading' => rest.fetch('leading'))
            if -position <= leading + trailing
              source['default'] = site.metadata.dig('argument_value_facts', rest.fetch('indices').first + position + trailing)
            end
            source
          else
            reserved = [slot.fetch('trailing', 0) - trailing, 0].max + rest.fetch('trailing')
            slot.merge('position' => position - leading + rest.fetch('leading'), 'trailing' => reserved)
          end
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
