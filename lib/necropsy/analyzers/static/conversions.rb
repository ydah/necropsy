# frozen_string_literal: true

require_relative 'forwarded_arities'

module Necropsy
  module Analyzers
    module Static
      module Conversions
        KERNEL_CONVERSIONS = { 'Array' => 'to_ary', 'Hash' => 'to_hash', 'String' => 'to_str' }.freeze

        private

        def kernel_conversion_calls(graph, site)
          arguments = site.metadata['arguments']
          return [] unless arguments && arguments['positional_count'] == 1 && arguments['keywords'].empty?

          index = site.metadata['dynamic_dispatch'] ? 1 : 0
          fact = argument_result(graph, site, index, site.metadata.dig('argument_value_facts', index))
          return [] unless fact && native_kernel_conversion?(graph, site)

          receivers = ValueFact.receiver_choices(fact).flat_map do |choice|
            kind, _, metadata = receiver_from_fact(choice)
            metadata.fetch('receiver_candidates').filter_map do |owner|
              choice.merge('values' => [owner]) unless kind == :instance && native_type?(graph, owner, site.message)
            end
          end
          receivers.flat_map.with_index { |receiver, position| kernel_conversion_argument(graph, site, receiver, position) }
        end

        def native_kernel_conversion?(graph, site)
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

        def kernel_conversion_argument(graph, site, fact, index)
          message = KERNEL_CONVERSIONS.fetch(site.message)
          conversion = derived_protocol_site(site, message, [:argument, 0], index: index, receiver_fact: fact)
          lookup = graph.method_lookup(conversion)
          unproven = lookup.reason == 'constructor_result_unproven'

          targets = site.test ? lookup.targets : lookup.targets.reject(&:test)
          string = message == 'to_str'
          calls = conversion_hooks(graph, conversion)
          uncertain = unproven || calls.any? || targets.any? do |target|
            !lookup.complete? || graph.method_signatures.dig(target.graph_id, 'conditional_definition')
          end
          unless uncertain || message == 'to_hash'
            entries = lookup.lookup_chain.map { |owner| [owner, '#'] }
            entries.concat(lookup.lookup_chain.map { |owner| [owner, '.'] }) if conversion.receiver_kind == :constant
            uncertain = graph.possibly_unavailable?(conversion, entries)
          end
          conversion.metadata['possible_conversion'] = true if uncertain
          calls << conversion if unproven || targets.any? || calls.any?
          return calls if message == 'to_hash'

          arity_mismatch = lookup.rejected_targets.any? do |target|
            target.reason == 'arity_mismatch' && !graph.method_signatures.dig(target.definition_id, 'conditional_definition')
          end
          return calls if arity_mismatch && !uncertain

          results = targets.map { |target| graph.method_signatures.dig(target.graph_id, 'conversion_result') }.uniq
          return calls if !uncertain && results == [string ? 'non_nil' : 'array']

          fallback = derived_protocol_site(site, string ? 'to_s' : 'to_a', [:argument, 0], index: index, receiver_fact: fact)
          hooks = string ? conversion_hooks(graph, fallback) : implicit_sites(fallback, graph: graph)
          callbacks = [fallback, *hooks].select do |callback|
            result = graph.method_lookup(callback)
            %w[core_protocol constructor_result_unproven].include?(result.reason) || result.targets.any? { |target| callback.test || !target.test }
          end
          callbacks.unshift(fallback) if callbacks.any? && !callbacks.first.equal?(fallback)
          callbacks.each { |call| call.metadata['possible_conversion'] = true } if uncertain || (!results.empty? && results != ['nil'])
          calls.concat(callbacks)
        end

        def argument_result(graph, site, index, direct = nil, pending: nil, binding: nil, collections: false)
          id = site.metadata['argument_result_ids']&.[](index.to_s)
          element_read = site.metadata.dig('argument_element_reads', index.to_s) if collections
          result_from_producers(graph, id, direct, pending: pending, binding: binding, element_read: element_read)
        end

        def result_from_producers(graph, id, direct, pending: nil, binding: nil, default_call: nil, element_read: nil)
          return direct if !id || (direct && !id.is_a?(Array))

          results = Array(id).filter_map do |source|
            producer = graph.unique_call_site(source)
            next unless producer

            receiver = default_call ? return_receiver_binding(graph, producer.caller_id, default_call) : binding
            if pending
              pending << if element_read
                           [producer, receiver, element_read]
                         else
                           receiver ? [producer, receiver] : producer
                         end
              next
            end
            conversion_result(graph, producer, binding: receiver)
          end
          if pending
            # A conditional expression can have just one identifiable producer and another unknown path.
            return direct || (ValueFact.unknown(:possible_collection_input).to_h if id.is_a?(Array) && id.size == 1)
          end
          return results.first unless id.is_a?(Array)

          ValueFact.possible_receivers(results << direct)
        end

        def return_receiver_binding(graph, caller_id, call)
          kind = call.receiver_kind
          fact = call.metadata['receiver_value_fact']
          if call.bound_method_invocation?
            summary = fact.fetch('summary')
            kind = summary['receiver_kind']&.to_sym
            owners = summary['receiver_values']
            fact = nil
          end
          if %i[implicit self super].include?(kind)
            caller = graph.nodes.exact(call.caller_id)
            kind = caller&.kind == :instance_method || caller&.defined_via == :dynamic_define_method ? :instance : :constant
            owner = caller&.owner
          elsif %i[constant instance].include?(kind)
            candidates = owners || call.metadata['receiver_candidates']
            owner = candidates&.find { |name| graph.class_info(name) } || owners&.first || call.receiver_name
            if owners && owners.size > 1
              type = kind == :constant ? :class_object : :instance_types
              fact = ValueFact.new(kind: type, values: owners).to_h
            end
          elsif fact
            kind, owner, = receiver_from_fact(fact)
          end
          return unless owner

          [caller_id, kind, owner, fact, call.test]
        end

        def each_bound_return_call(graph, call, binding, receivers, &)
          reflection = call.metadata['receiver_value_fact'] if call.bound_method_invocation?
          if receivers && (value = produced_receiver(graph, call, binding))
            if value['origin'] == 'possible_collection_input'
              reflection ? bind_return_call(call, reflection, :unknown, nil, nil, call.test, &) : yield(call)
            end
            return ValueFact.receiver_choices(value).each do |choice|
              kind, owner, = receiver_from_fact(choice)
              bind_return_call(call, reflection, kind, owner, choice, call.test, &)
            end
          end
          if reflection && reflection.dig('summary', 'receiver_kind') == 'constant' && reflection.fetch('values').intersect?(%w[new allocate])
            owners = reflection.dig('summary', 'receiver_values')
            fact = ValueFact.new(kind: :class_object, values: owners).to_h
            return bind_return_call(call, reflection, :constant, owners.first, fact, call.test, &)
          end
          implicit = %i[implicit self].include?(call.receiver_kind) ||
                     (reflection && %w[implicit self].include?(reflection.dig('summary', 'receiver_kind')))
          return yield(call) unless implicit && binding && binding.first == call.caller_id

          _, kind, owner, fact, test = binding
          bind_return_call(call, reflection, kind, owner, fact, test, &)
        end

        def produced_receiver(graph, call, binding)
          ids = call.metadata.dig('argument_result_ids', 'receiver:result')
          choices = call.metadata['receiver_choices']
          return choices unless ids

          facts = Array(ids).map { |id| conversion_result(graph, graph.unique_call_site(id), binding: binding, receivers: false) }
          facts << choices if choices
          facts.size == 1 ? facts.first : ValueFact.possible_receivers(facts)
        end

        def bind_return_call(call, reflection, kind, owner, fact, test)
          metadata = call.metadata.merge('receiver_candidates' => [owner], 'receiver_value_fact' => fact)
          if reflection
            metadata['original_message'] = reflection.dig('summary', 'reflection_kind')
            metadata['symbol_reference'] = true
            reflection.fetch('values').each do |message|
              yield call.with(message: message, receiver_kind: kind, receiver_name: owner, metadata: metadata, test: test)
            end
          else
            if %i[implicit self].include?(call.receiver_kind)
              metadata['implicit_private_dispatch'] = call.metadata['original_message'] != 'public_send'
            end
            yield call.with(receiver_kind: kind, receiver_name: owner, metadata: metadata, test: test)
          end
        end

        def conversion_result(graph, site, constructors: true, reads: {}, binding: nil, receivers: constructors && !reads.nil?, invocations: {})
          return unless site

          results = returned_values(graph, site, reads: reads, constructors: constructors, invocations: invocations,
                                                 binding: binding, receivers: receivers) do |signature, call, pending, parents, receiver|
            if signature&.fetch('relative_constructor_return', false)
              owners = call.metadata.dig('receiver_value_fact', 'summary', 'receiver_values')
              owners = [call.receiver_name] if owners.to_a.empty? && call.receiver_name
              ValueFact.instance_types(owners).to_h if owners&.any?
            elsif (slot = signature&.[]('returned_parameter')) && call.metadata['arguments']
              returned_parameter(graph, call, slot, signature, pending, parents, receiver)
            else
              signature&.fetch('conversion_return', nil)
            end
          end.uniq
          return results.first if results.size == 1

          ValueFact.possible_receivers(results)
        end

        def returned_parameter(graph, site, slot, signature, pending, delegation, binding)
          facts = []
          each_return_operand(graph, site, slot, signature, delegation, pending, binding) do |_, value|
            facts << value if value
          end
          facts.size == 1 ? facts.first : ValueFact.possible_receivers(facts)
        end

        def each_return_operand(graph, site, slot, signature, delegation, pending, binding, collections: false)
          id, invocations = delegation
          unless invocations.key?(site.caller_id)
            each_conversion_call(graph, site) do |call|
              rest = call.metadata['forwarded_rest']
              projection = rest && rest['writes'] ? ForwardedRest.new(rest, 0) : nil
              operand = block_operand(
                graph, call, slot, signature, projection,
                pending: pending, binding: binding, collections: collections, target: id, invocations: invocations
              )
              yield call, operand&.[](1), binding
            end
            return
          end

          callers = nil
          lookup = Hash.new { callers ||= invocations.transform_values(&:keys) }
          arities = ForwardedArities.new(graph, lookup) { |call| conversion_targets(graph, call) }
          requests = []
          each_conversion_call(graph, site) { |call| requests << [call, id, slot, nil, binding] }
          seen = Set.new
          projection_counts = nil
          requests.each do |request|
            next unless seen.add?(request)

            call, target, input, requirement, receiver = request
            if input['array_path'].is_a?(Array)
              projection_counts ||= Hash.new(0)
              key = [call, target, input.except('array_path'), requirement, receiver]
              if (projection_counts[key] += 1) > FlowInterpreter::MAX_ATOMS
                requests << [call, target, input.merge('array_path' => :any), requirement, receiver]
                next
              end
            end

            defaults = graph.method_signatures.dig(target, 'argument_result_ids')
            options = { pending: pending, binding: receiver, collections: collections, invocations: invocations }
            each_block_operand(graph, arities, call, input, target, requirement, defaults, **options) do |_, value, source, required|
              yield call, value, receiver if value
              next unless source

              invocations[call.caller_id]&.each do |parent, contexts|
                contexts.each do |context|
                  (source['alternatives'] || [source]).each do |arg|
                    requests << [parent, call.caller_id, arg, required, context] unless arg['parameter_owner']
                  end
                end
              end
            end
          end
        end

        def result_conversions(graph, site)
          fact = conversion_result(graph, site)
          return [] unless fact

          site.metadata.fetch('result_conversions').flat_map do |message, mode|
            ValueFact.receiver_choices(fact).flat_map.with_index do |choice, index|
              choice = choice.merge('origin' => 'possible_collection_input') if mode == 'possible'
              operand_conversion(graph, site, :return_value, choice, index, message)
            end
          end
        end

        def forwarded_block_conversions(graph, sites)
          pending = []
          graph.method_signatures.each do |id, signature|
            signature['block_conversions']&.each { |slot| pending << [id, slot] }
          end
          return [] if pending.empty?

          callers = conversion_callers(graph, sites)
          arities = ForwardedArities.new(graph, callers) { |site| conversion_targets(graph, site) }
          seen = Set.new
          projection_counts = nil
          inputs = {}
          pending.each do |request|
            next unless seen.add?(request)

            id, slot, requirement, consumer_id, defaults_id = request
            if slot['array_path'].is_a?(Array)
              # Recursive forwarding can request exponentially many different paths through the same argument.
              key = [id, slot.except('array_path'), requirement, consumer_id, defaults_id]
              projection_counts ||= Hash.new(0)
              if (projection_counts[key] += 1) > FlowInterpreter::MAX_ATOMS
                pending << [id, slot.merge('array_path' => :any), requirement, consumer_id, defaults_id]
                next
              end
            end
            if (owner = slot['parameter_owner'])
              consumer_id ||= slot['capture_use_site'] || graph.call_sites_for_caller(id).first&.call_site_id
              pending << [owner, slot.except('parameter_owner', 'capture_use_site'), nil, consumer_id] if consumer_id
              next
            end

            target = graph.nodes.exact(id)
            next unless target

            consumer = graph.unique_call_site(consumer_id) if consumer_id
            next if consumer_id && !consumer

            default_results = graph.method_signatures.dig(defaults_id || id, 'argument_result_ids')
            if (slot['default'] || slot['default_result']) && arities.entry?(id) && (entry = graph.call_sites_for_caller(id).first)
              fact = result_from_producers(graph, default_results&.[](slot['default_result']), slot['default'])
              if fact
                receiver = slot['position'].is_a?(String) ? "keyword_#{slot['position']}" : [:argument, slot['position']]
                anchor = consumer || entry
                (inputs[anchor.call_site_id] ||= [anchor, []]).last << [receiver, fact.merge('origin' => 'possible_collection_input')]
              end
            end
            callers[target.name].fetch(id, []).each do |site|
              if site.metadata['alias_method'] || (site.metadata['zsuper'] && !site.metadata['conversion_arguments'])
                pending << [site.caller_id, slot, requirement, consumer_id, defaults_id || id]
                next
              end

              each_block_operand(graph, arities, site, slot, id, requirement, default_results) do |receiver, fact, source, required, origins|
                if source
                  (source['alternatives'] || [source]).each do |input|
                    use_id = consumer_id || (site.call_site_id if input['parameter_owner'])
                    pending << [site.caller_id, input, required, use_id]
                  end
                end
                next unless fact

                # A capture's supplier can run without an invocation of the generated method.
                if consumer
                  origins = [consumer]
                  fact = fact.merge('origin' => 'possible_collection_input')
                end
                (origins || [site]).each do |origin|
                  anchor = origin || site
                  (inputs[anchor.call_site_id] ||= [anchor, []]).last << [receiver, fact]
                end
              end
            end
          end
          inputs.values.flat_map do |site, operands|
            choices = operands.flat_map { |receiver, fact| ValueFact.receiver_choices(fact).map { |choice| [receiver, choice] } }
            choices.uniq.flat_map.with_index { |(receiver, fact), index| operand_conversion(graph, site, receiver, fact, index) }
          end
        end

        def returned_arguments(graph, site, key)
          id = site.metadata.dig('argument_result_ids', key)
          return if id.is_a?(Array)

          source = graph.unique_call_site(id)
          return unless source

          results = returned_values(graph, source) do |signature, _call|
            [signature&.[]('returned_arguments'), signature&.[]('returns_non_symbol_keywords'), signature&.[]('returned_string_entries')]
          end.uniq
          return [] if results.empty? && source.message == 'to_a' && source.receiver_kind == :instance && source.receiver_name == 'NilClass'
          return if results.empty?

          values, non_symbol, strings = results.first
          return unless results.all? { |entries, flag| entries == values && flag == non_symbol }

          yield(results.one? ? strings : nil) if non_symbol && block_given?
          values
        end

        def expand_result_splats(graph, site)
          metadata = site.metadata
          expansions = nil
          metadata['argument_result_ids']&.each_key do |key|
            next unless key.start_with?('splat:')

            values = returned_arguments(graph, site, key)
            next unless values.is_a?(Array)

            (expansions ||= {})[key.delete_prefix('splat:')] = [{ 'replace' => values }]
          end
          return metadata unless expansions

          rest = metadata['forwarded_rest'] || { 'indices' => [], 'leading' => 0, 'trailing' => 0 }
          indices = (rest.fetch('indices') + expansions.keys.map(&:to_i)).sort
          writes = rest.fetch('writes', {}).merge(expansions)
          metadata.merge('forwarded_rest' => rest.merge('indices' => indices, 'writes' => writes))
        end

        def each_returned_call(graph, site, &)
          if (original = site.metadata['unexpanded_positional_arguments'])
            fallback = site.metadata.except('argument_value_facts', 'argument_result_ids', 'argument_element_reads', 'forwarded_parameters',
                                            'forwarded_rest', 'unexpanded_positional_arguments')
            each_returned_call(graph, site.with(metadata: fallback.merge(original, 'possible_arguments' => true)), &)
          end

          metadata = expand_result_splats(graph, site)
          unknown_rest = metadata.dig('forwarded_rest', 'uncertain')
          unknown_keywords = metadata['uncertain_keyword_writes']
          if (writes = metadata.dig('forwarded_rest', 'writes')) && writes.any? { |_, edits| edits.any? { |edit| edit['from_result'] } }
            resolved = writes.transform_values do |edits|
              edits.map do |edit|
                next edit unless (key = edit['from_result'])

                values = returned_arguments(graph, site, key)
                unknown_rest = true unless values.is_a?(Array)
                values.is_a?(Array) ? { edit.fetch('operation') => values } : {}
              end
            end
            metadata = metadata.merge('forwarded_rest' => metadata.fetch('forwarded_rest').merge('writes' => resolved))
          end
          if (sources = metadata['keyword_sources'])
            metadata = merge_returned_keywords(graph, site, metadata, sources) { unknown_keywords = true }
          end
          uncertain_keys = metadata['uncertain_keyword_splat'] || unknown_keywords
          if !metadata.equal?(site.metadata) && (metadata['uncertain_splat_result'] || uncertain_keys)
            metadata = metadata.merge('possible_arguments' => true)
            yield site.with(metadata: site.metadata.merge('possible_arguments' => true))
          end
          if uncertain_keys && !metadata['non_symbol_keywords'] && metadata.dig('arguments', 'keywords').empty?
            metadata = metadata.merge('possible_arguments' => true)
            yield site.with(metadata: metadata.merge('non_symbol_keywords' => true))
          end
          unless unknown_rest || unknown_keywords
            yield metadata.equal?(site.metadata) ? site : site.with(metadata: metadata)
            return
          end

          metadata = metadata.merge('possible_arguments' => true)
          yield site.with(metadata: metadata)
          fallback = metadata.merge('arguments' => metadata.fetch('arguments').merge('complete' => false))
          fallback['forwarded_rest'] = metadata.fetch('forwarded_rest').except('writes') if unknown_rest
          fallback['forwarded_keywords_except'] = graph.method_signatures.dig(site.caller_id, 'accepted_keywords') || [] if unknown_keywords
          yield site.with(metadata: fallback)
        end

        def merge_returned_keywords(graph, site, metadata, sources)
          values = {}
          strings = {}
          fallbacks = []
          sources.each do |source|
            if source.is_a?(String)
              values.delete(source)
            elsif source['string_key']
              strings.delete(source['string_key'])
            elsif source['incoming_except']
              fallbacks |= values.keys - source.fetch('incoming_except')
            else
              result = returned_arguments(graph, site, source.fetch('from_result')) do |entries|
                metadata = metadata.merge('non_symbol_keywords' => true)
                strings.merge!(entries) if entries
              end
              unless result.is_a?(Hash)
                yield
                next
              end

              fallbacks -= result.keys
              values.merge!(result)
            end
          end
          metadata = metadata.merge('keyword_string_value_facts' => metadata.fetch('keyword_string_value_facts', {}).merge(strings)) if strings.any?
          if values.any?
            metadata = metadata.dup
            names = values.keys
            metadata['keyword_value_facts'] = metadata.fetch('keyword_value_facts', {}).merge(values)
            metadata['forwarded_parameters'] = metadata['forwarded_parameters']&.except(*names)
            metadata['forwarded_keywords_except'] |= names - fallbacks if metadata['forwarded_keywords_except']
            metadata['argument_result_ids'] = metadata['argument_result_ids']&.except(*names)
            arguments = metadata.fetch('arguments')
            metadata['arguments'] = arguments.merge('keywords' => (arguments.fetch('keywords') | names).sort)
          end
          metadata
        end

        def each_conversion_call(graph, site, &)
          variants = site.metadata['conversion_arguments']
          return each_returned_call(graph, site, &) unless variants

          context = site.metadata.except(*RubyProtocols::ARGUMENT_METADATA)
          variants.each do |arguments|
            each_returned_call(graph, site.with(metadata: context.merge(arguments)), &)
          end
        end

        def conversion_callers(graph, sites)
          by_name = sites.group_by(&:message)
          reflected = {}
          %w[send public_send __send__].each do |message|
            by_name[message]&.each do |site|
              next if site.metadata['dynamic_dispatch'] || !site.metadata.dig('argument_result_ids', 'splat:0')

              values = returned_arguments(graph, site, 'splat:0')
              next unless values.is_a?(Array) && %w[symbol_set string_set].include?(values.first&.[]('kind'))

              arguments = site.metadata.fetch('arguments')
              adjusted = arguments.merge('positional_count' => arguments.fetch('positional_count') - 1)
              metadata = site.metadata.merge('arguments' => adjusted, 'dynamic_dispatch' => true, 'possible_arguments' => true)
              values.first.fetch('values').each { |name| (reflected[name] ||= []) << site.with(message: name, metadata: metadata) }
            end
          end
          %w[call [] === bind_call].each do |message|
            by_name[message]&.each do |site|
              fact = site.metadata['receiver_value_fact']
              next unless fact&.dig('summary', 'reflection_kind')

              fact.fetch('values').each { |name| (reflected[name] ||= []) << site }
            end
          end

          Hash.new do |cache, name|
            callers = {}
            (by_name.fetch(name, []) + reflected.fetch(name, [])).each do |site|
              next if site.metadata['symbol_reference']
              next unless site.metadata['arguments'] || site.metadata['alias_method']

              each_conversion_call(graph, site) do |call|
                conversion_targets(graph, call).each { |target| (callers[target.graph_id] ||= []) << call }
              end
            end
            cache[name] = callers
          end
        end

        def returned_element(graph, call, index, binding, reads, invocations)
          ids = call.metadata.dig('argument_result_ids', 'receiver:element')
          return unless ids

          callers = enclosing_invocations(invocations, [call]) if invocations&.any?
          key = [call.call_site_id, binding, callers]
          return reads[key] if reads.key?(key)
          return if reads.size > FlowInterpreter::MAX_ATOMS

          # Reserve a read before following nested elements so recursive defaults terminate.
          reads[key] = nil
          reads[key] = if ids.is_a?(Array)
                         combine_elements(ids.filter_map { |id| element_from_result(graph, call, index, id, binding, reads, callers) })
                       else
                         element_from_result(graph, call, index, ids, binding, reads, callers)
                       end
        end

        def combine_elements(elements)
          return elements.first if elements.size <= 1

          [elements.first.first, ValueFact.possible_receivers(elements.map(&:last))]
        end

        def element_from_result(graph, call, index, id, binding, reads, callers)
          pending = [[graph.unique_call_site(id), binding, call, callers]]
          elements = []
          histories = {}
          widened = {}
          until pending.empty?
            source, receiver, reader, invocations = pending.pop
            next unless source

            key = [source.call_site_id, receiver]
            writes = Array(reader.metadata.dig('argument_result_ids', 'receiver:element:writes'))
            seen = histories[key] ||= Set.new
            if reader.metadata['opaque_element_write'] || seen.size >= FlowInterpreter::MAX_ATOMS
              known = widened[key]
              next if known && writes.all? { |write| known.include?(write) }

              (widened[key] ||= Set.new).merge(writes)
              reader = reader.with(metadata: reader.metadata.merge('opaque_element_write' => true))
            else
              next unless seen.add?(writes)
            end

            scope = invocations ? invocations.transform_values(&:dup) : {}
            returned_values(graph, source, binding: receiver, invocations: scope) do |signature, producer, _, parents, context|
              next unless signature

              if signature['returned_parameter'] && producer.metadata['arguments']
                elements.concat(parameter_elements(graph, reader, index, signature, producer, parents, context, reads) do |origin, owner, projected|
                  pending << [origin, owner, projected, parents.last]
                end)
              elsif !signature['returned_arguments'] && (literal = signature['returned_array'] || signature['returned_hash'])
                inputs = parents.last.merge(parents.first => { producer => [context] })
                ids = signature['argument_result_ids']
                collection = resolve_collection(graph, literal, producer, context, ids, inputs, reads, target: parents.first)
                elements << element_from_signature(graph, reader, index, signature.merge(collection)) if collection
              else
                elements << element_from_signature(graph, reader, index, signature)
              end
              nil
            end
          end
          combine_elements(elements.compact.uniq)
        end

        def parameter_elements(graph, reader, index, signature, producer, parents, binding, reads)
          slot = signature.fetch('returned_parameter')
          writes = signature.dig('argument_result_ids', slot['element_writes'])
          reader = parameter_element_reader(reader, writes, slot['opaque_element_write'])
          sources = []
          results = []
          each_return_operand(graph, producer, slot, signature, parents, sources, binding, collections: true) do |call, argument, receiver|
            ids = argument&.[]('argument_result_ids') || call.metadata['argument_result_ids']
            default_call = argument&.[]('default_collection')
            members = default_input_values(graph, argument, parents.last, receiver, reads: reads)
            target = argument&.[]('default_target')
            scope = target ? parents.last.merge(target => { default_call => [receiver] }) : parents.last
            choices = argument&.dig('summary', 'collection_choices') || [argument]
            elements = choices.filter_map do |choice|
              collection = resolve_collection(graph, choice, default_call || call, receiver, ids, scope, reads, target: target, members: members)
              element_from_signature(graph, reader, index, collection) if collection
            end
            elements << [elements.first.first, nil] if elements.size < choices.size && elements.any?
            results.concat(elements.uniq)
          end
          sources.each do |source|
            origin, receiver, read = source
            yield origin, receiver, argument_element_reader(reader, origin, read)
          end
          results
        end

        def default_input_values(graph, argument, invocations, binding, pending = nil, reads: nil)
          target = argument&.[]('default_target')
          return unless target

          signature = graph.method_signatures[target]
          return unless signature&.key?('default_inputs')

          call = argument.fetch('default_collection')
          Hash.new do |cache, name|
            slot = signature.fetch('default_inputs').fetch(name)
            cache[name] = default_member_value(graph, call, slot, signature, [target, invocations || {}], binding, pending, reads: reads)
          end
        end

        def default_member_value(graph, call, slot, signature, parents, binding, pending, reads: nil)
          requests = pending || []
          direct = returned_parameter(graph, call, slot, signature, requests, parents, binding)
          return direct if pending || requests.empty?

          target, scope = parents
          results = requests.map do |producer, owner|
            inputs = producer.caller_id == target ? scope.merge(target => { call => [binding] }) : scope
            collection_conversion(graph, producer, owner, reads, inputs)
          end
          results << direct if direct
          results.size == 1 ? results.first : ValueFact.possible_receivers(results)
        end

        def argument_element_reader(reader, producer, read)
          history = producer.metadata['argument_element_history'] if read
          return reader unless history

          order, captured = read
          offsets, opaque = history
          count = offsets.bsearch_index { |position| (position <=> order) >= 0 } unless captured
          writes = producer.metadata.dig('argument_result_ids', 'element:argument:writes')
          parameter_element_reader(reader, count ? writes.take(count) : writes, captured || (opaque && opaque < order.first))
        end

        def parameter_element_reader(reader, incoming, opaque)
          return reader unless incoming&.any? || opaque

          metadata = reader.metadata.dup
          if incoming
            sources = metadata.fetch('argument_result_ids')
            writes = incoming + Array(sources['receiver:element:writes'])
            opaque ||= metadata['opaque_element_write'] || writes.size > FlowInterpreter::MAX_ATOMS
            metadata['argument_result_ids'] = sources.merge('receiver:element:writes' => opaque ? writes.uniq : writes)
          end
          metadata['opaque_element_write'] = true if opaque
          reader.with(metadata: metadata)
        end

        def resolve_collection(graph, argument, call, receiver, ids, scope, reads, target: nil, members: nil)
          caller = target || call.caller_id
          collection_argument_signature(argument) do |item|
            next members&.[](item['default_input']) if item['default_input']

            value = collection_item_from_result(graph, ids, item, binding: receiver, default_call: target && call, reads: reads, invocations: scope)
            slot = item['parameter']
            next value unless slot && scope.key?(caller)

            if slot['alternatives']
              values = slot['alternatives'].map { |input| collection_parameter(graph, caller, input, scope, reads) }
              ValueFact.possible_receivers(values << value)
            else
              collection_parameter(graph, caller, slot, scope, reads)
            end
          end
        end

        def collection_parameter(graph, target, slot, invocations, reads)
          signature = graph.method_signatures[target]
          results = invocations.fetch(target).flat_map do |site, contexts|
            contexts.map { |context| default_member_value(graph, site, slot, signature, [target, invocations], context, nil, reads: reads) }
          end
          results.size == 1 ? results.first : ValueFact.possible_receivers(results)
        end

        def collection_argument_signature(argument)
          entries = argument&.dig('summary', 'entries')
          resolve = ->(item) { yield item if item.is_a?(Hash) }
          case argument&.dig('summary', 'type')
          when 'array'
            items = entries&.values || argument.dig('summary', 'arrays', argument.dig('summary', 'root') || 0)
            { 'returned_arguments' => items.map(&resolve) } if items
          when 'hash'
            if entries
              { 'returned_arguments' => entries.fetch('symbol').transform_values(&resolve),
                'returned_string_entries' => entries.fetch('string').transform_values(&resolve) }
            end
          end
        end

        def element_from_signature(graph, call, index, signature)
          values = signature['returned_arguments']
          reader = signature.dig('returned_readers', call.message)
          changed = call.metadata.dig('argument_result_ids', 'receiver:element:writes') || call.metadata['opaque_element_write']
          if values.is_a?(Array) && index.is_a?(Integer)
            owner = 'Array'
            present = changed || index.between?(-values.size, values.size - 1)
            value = returned_array_element(graph, call, values, index) if present
          elsif values.is_a?(Hash) && index.is_a?(Array)
            owner = 'Hash'
            entries = { 'symbol' => values, 'string' => signature.fetch('returned_string_entries', {}) }
            kind, names = index
            selected = if names
                         entries.fetch(kind).slice(*names).values
                       elsif kind
                         entries.fetch(kind).values
                       else
                         entries.values.flat_map(&:values)
                       end
            present = changed || !selected.empty?
            writers = Array(signature.dig('returned_readers', 'hash_writers'))
            value = returned_hash_element(graph, call, entries, index, writers, selected) if present
          end
          return unless owner && (present || reader)

          [owner, reader ? ValueFact.possible_receivers([reader, value]) : value]
        end

        def element_write(graph, site, &)
          change = site.metadata['element_write']
          ids = site.metadata['argument_result_ids']
          return change unless change && ids

          resolve = ->(value) { collection_item_from_result(graph, ids, value, &) }
          change.to_h do |operation, input|
            output = case operation
                     when 'hash_entries'
                       input.map { |kind, names, value| [kind, names, resolve.call(value)] }
                     when 'value' then resolve.call(input)
                     when 'append', 'prepend', 'replace', 'values' then input.map(&resolve)
                     else input
                     end
            [operation, output]
          end
        end

        def collection_item_from_result(graph, ids, value, binding: nil, default_call: nil, reads: nil, invocations: nil)
          key = value&.[]('argument_result')
          return value unless key

          sources = ids&.[](key)
          results = Array(sources).map do |id|
            producer = graph.unique_call_site(id)
            receiver = default_call && producer ? return_receiver_binding(graph, producer.caller_id, default_call) : binding
            collection_conversion(graph, producer, receiver, reads, invocations)
          end
          uncertain = sources.is_a?(Array) || results.empty? || results.any? { |result| !result || result['origin'] == 'possible_collection_input' }
          yield if block_given? && uncertain
          results << value if value['exact'] || value.dig('summary', 'receiver_choices')
          results.size == 1 && !sources.is_a?(Array) ? results.first : ValueFact.possible_receivers(results)
        end

        def collection_conversion(graph, producer, binding, reads, invocations)
          return unless producer

          scope = invocations&.key?(producer.caller_id) ? enclosing_invocations(invocations, [producer]).transform_values(&:dup) : {}
          conversion_result(graph, producer, reads: reads, binding: binding, receivers: false, invocations: scope)
        end

        def returned_array_element(graph, call, values, index)
          writes = call.metadata.dig('argument_result_ids', 'receiver:element:writes')
          return values[index] unless writes || call.metadata['opaque_element_write']

          possible = call.metadata['opaque_element_write']
          history = [[]]
          new_values = []
          Array(writes).each do |id|
            site = graph.unique_call_site(id)
            change = site && element_write(graph, site) { possible = true }
            unless change
              possible = true
              next
            end

            new_values.concat(change.values_at('append', 'prepend', 'replace', 'values').compact.flatten(1))
            new_values << change['value'] if change.key?('value')
            next if possible

            if change.key?('hash_entries') || !native_collection_write?(graph, site, 'Array')
              possible = true
              next
            end

            updated = history.map { |edits| edits + [change] }
            history = site.metadata['possible_element_write'] ? history + updated : updated
            possible = history.size > FlowInterpreter::MAX_ATOMS
          end
          return ValueFact.possible_receivers(values + new_values) if possible

          results = history.map do |edits|
            rest = { 'indices' => [0], 'leading' => 0, 'trailing' => 0, 'writes' => { '0' => edits } }
            projection = ForwardedRest.new(rest, values.size)
            width = projection.size_delta + 1
            position = index.negative? ? index + width : index
            next unless position.between?(0, width - 1)

            input = projection.input(position, from_end: false)
            input&.key?('position') ? values[input.fetch('position')] : input
          end.uniq
          return ValueFact.possible_receivers(values + new_values) if results.any? { |fact| fact&.[]('kind') == 'unknown' }

          results.size == 1 ? results.first : ValueFact.possible_receivers(results)
        end

        def returned_hash_element(graph, call, entries, index, writers, values)
          writes = call.metadata.dig('argument_result_ids', 'receiver:element:writes')
          possible = call.metadata['opaque_element_write']
          return values.first if !writes && !possible && values.size == 1

          fallback = entries.values.flat_map(&:values)
          kind, names = index
          Array(writes).each do |id|
            site = graph.unique_call_site(id)
            change = site && element_write(graph, site) { possible = true }
            updates = change&.[]('hash_entries')
            updates = [] if site&.message == 'clear' && change
            unless updates
              possible = true
              next
            end

            fallback.concat(updates.map(&:last))
            next if possible

            if writers.include?(FlowInterpreter::ANY_HASH_WRITER) || writers.include?(site.message) || !native_collection_write?(graph, site, 'Hash')
              possible = true
              next
            end

            previous = values
            values = [] if %w[clear replace].include?(site.message)
            updates.each do |type, keys, value|
              next if kind && type && type != kind
              next if names && keys && !names.intersect?(keys)

              possible = true if value&.[]('kind') == 'unknown'
              exact = kind && type && names&.one? && keys&.one?
              values = exact ? [value] : values | [value]
            end
            values |= previous if site.metadata['possible_element_write']
          end
          return ValueFact.possible_receivers(fallback) if possible

          values.size == 1 ? values.first : ValueFact.possible_receivers(values)
        end

        def native_collection_write?(graph, site, owner)
          metadata = site.metadata.merge('receiver_candidates' => [owner], 'core_container' => true)
          mutation = site.with(receiver_kind: :instance, receiver_name: owner, metadata: metadata)
          !graph.core_protocol_sites(mutation, owner).empty? && !graph.possibly_unavailable?(mutation, [[owner, '#']])
        end

        def returned_constructor(graph, call, binding, reads)
          if call.receiver_kind == :super && binding&.first == call.caller_id && binding[1] == :constant
            owner = binding[2]
            calls = []
            allocations = []
            native = constructor_returns(graph, call.with(receiver_name: owner), calls, allocations)
            return [calls, constructed_types(native ? [owner] : [], allocations)]
          end

          ids = call.metadata.dig('argument_result_ids', 'receiver:class')
          if ids
            classes = Array(ids).map do |id|
              conversion_result(graph, graph.unique_call_site(id), constructors: false, reads: reads, binding: binding)
            end
            classes << call.metadata['constructor_choices'] if call.metadata['constructor_choices']
            result = classes.size == 1 ? classes.first : ValueFact.possible_receivers(classes)
          elsif call.receiver_kind == :constant && call.receiver_name
            result = call.metadata['receiver_value_fact'] ||
                     ValueFact.new(kind: :class_object, values: [call.receiver_name], exact: true).to_h
          end
          return unless result

          choices = ValueFact.receiver_choices(result)
          fact = choices.find { |choice| choice['kind'] == 'class_object' }
          return unless fact

          calls = []
          allocations = []
          native = fact.fetch('values').select do |name|
            kind, owner, metadata = receiver_from_fact(fact.merge('values' => [name]))
            typed = call.with(receiver_kind: kind, receiver_name: owner, metadata: call.metadata.merge(metadata))
            constructor_returns(graph, typed, calls, allocations)
          end
          calls << [call, conversion_targets(graph, call)] if choices.size > 1
          allocations = native if call.message == 'allocate'
          [calls, constructed_types(native, allocations)]
        end

        def constructed_types(owners, allocations)
          return if owners.empty?

          fact = ValueFact.instance_types(owners)
          fact = fact.with(summary: { 'allocated_receivers' => allocations.uniq }) if allocations.any?
          fact.to_h
        end

        def constructor_returns(graph, typed, calls, allocations)
          pending = [typed]
          callers = {}
          seen = {}.compare_by_identity
          native = false
          until pending.empty?
            site = pending.pop
            next if seen[site]

            seen[site] = true
            targets = graph.method_lookup(site).targets
            native = true if targets.empty?
            resolved = resolve_return_aliases(graph, targets) do
              allocations << typed.receiver_name
              native = true
            end
            resolved.each do |target|
              signature = graph.method_signatures[target.graph_id] || {}
              native = true if signature['conditional_definition']
              delegation = [target.graph_id, callers] if site.receiver_kind == :super
              calls << [site, [target], delegation, typed.receiver_name] unless signature['returns_super']
              next unless signature['returns_super'] || signature['return_choices']&.any? { |choice| choice['returns_super'] }

              incoming = (callers[target.graph_id] ||= [])
              each_conversion_call(graph, site) { |call| incoming << call }
              graph.call_sites_for_caller(target.graph_id).each do |inner|
                pending << inner if inner.receiver_kind == :super && inner.message == typed.message && !inner.metadata['discarded_super']
              end
            end
          end
          native
        end

        def returned_values(graph, site, reads: nil, constructors: false, binding: nil, invocations: nil, receivers: false)
          pending = [binding ? [site, binding] : site]
          visited = Hash.new { |contexts, key| contexts[key] = {}.compare_by_identity }
          results = []
          deferred = []
          while pending.any? || deferred.any?
            unless (entry = pending.pop)
              deferred.each { |signature, call, target, receiver| results << yield(signature, call, pending, [target, invocations], receiver) }
              deferred.clear
              if pending.any?
                # A new argument may enter a previously visited wrapper with a different value.
                producers ||= Set.new
                scope = invocations&.any? ? enclosing_invocations(invocations, pending) : nil
                pending.select! { |request| producers.add?([request, scope]) }
                invocations = scope.transform_values(&:dup) if scope
                visited.clear
              end
              next
            end

            source, receiver = entry
            seen = visited[receiver]
            next if seen[source]

            seen[source] = true
            each_bound_return_call(graph, source, receiver, receivers) do |call|
              if constructors && %w[new allocate].include?(call.message) && (constructor = returned_constructor(graph, call, receiver, reads))
                calls, value = constructor
                results << value if value
                calls.each do |effective, matches, parents, owner|
                  parents&.last&.each do |target, inputs|
                    inputs.each do |input|
                      context = receiver if receiver&.first == input.caller_id
                      record_return_invocation(invocations, target, input, context)
                    end
                  end
                  collect_returns(graph, effective, matches, pending, results, invocations, deferred, binding: receiver, constructor_owner: owner)
                end
                next
              end

              element = reads && (index = call.metadata['element_index']) && returned_element(graph, call, index, receiver, reads, invocations)
              if element
                owner, value = element
                metadata = call.metadata.merge('receiver_candidates' => [owner], 'core_container' => true)
                call = call.with(receiver_kind: :instance, receiver_name: owner, metadata: metadata)
              end
              targets = conversion_targets(graph, call)
              if targets.empty?
                results << (element ? value : nil) if element || !source.equal?(site)
              elsif element && targets.any? { |target| graph.method_signatures.dig(target.graph_id, 'conditional_definition') }
                results << value
              end
              collect_returns(graph, call, targets, pending, results, invocations, deferred, binding: receiver)
            end
          end
          results
        end

        def enclosing_invocations(invocations, producers)
          callers = producers.map { |source, _| source.caller_id }
          enclosing = {}
          callers.each do |id|
            next if enclosing.key?(id) || !invocations.key?(id)

            enclosing[id] = invocations.fetch(id)
            enclosing[id].each_key { |call| callers << call.caller_id }
          end
          enclosing
        end

        def record_return_invocation(invocations, target, call, binding)
          inputs = (invocations[target] ||= {})
          contexts = inputs[call]
          inputs[call] = contexts ? contexts | [binding] : [binding]
        end

        def collect_returns(graph, call, targets, pending, results, invocations, requests, binding: nil, constructor_owner: nil)
          resolved = resolve_return_aliases(graph, targets) do
            owner = call.receiver_name if call.receiver_kind == :constant
            results << constructed_types([owner], [owner]) if owner
          end
          resolved.each do |target|
            direct = false
            receiver = if constructor_owner
                         fact = ValueFact.new(kind: :class_object, values: [constructor_owner]).to_h
                         [target.graph_id, :constant, constructor_owner, fact, call.test]
                       elsif binding || %i[instance constant].include?(call.receiver_kind)
                         return_receiver_binding(graph, target.graph_id, call)
                       end
            inner_calls = graph.call_sites_for_caller(target.graph_id).select { |inner| inner.metadata['returned_value'] }
            inner_calls.each do |inner|
              mode = inner.metadata.fetch('returned_value')

              pending << (receiver ? [inner, receiver] : inner)
              direct = true if mode == 'direct'
            end
            if invocations && call.metadata['arguments'] && !inner_calls.empty?
              each_conversion_call(graph, call) { |input| record_return_invocation(invocations, target.graph_id, input, binding) }
            end
            next if direct

            signature = graph.method_signatures[target.graph_id]
            if (choices = signature&.[]('return_choices'))
              choices.each { |choice| requests << [signature.merge(choice), call, target.graph_id, binding] }
            else
              requests << [signature, call, target.graph_id, binding]
            end
          end
        end

        def resolve_return_aliases(graph, targets)
          return targets unless targets.any? { |target| target.defined_via == :alias_method }

          pending = targets.dup
          seen = {}
          resolved = []
          until pending.empty?
            target = pending.pop
            next if seen[target.graph_id]

            seen[target.graph_id] = true
            if target.defined_via == :alias_method
              original = graph.call_sites_for_caller(target.graph_id).find { |call| call.metadata['alias_method'] }
              next unless original

              if original.metadata['constructor_alias'] && graph.method_lookup(original).reason == 'builtin_constructor_alias'
                yield
              else
                pending.concat(conversion_targets(graph, original))
              end
            else
              resolved << target
            end
          end
          resolved
        end

        def conversion_targets(graph, site)
          targets = rta_candidates(graph, site, conversion: true)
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

        def each_block_operand(graph, arities, site, slot, id, requirement, default_results, **options)
          signature = graph.method_signatures[id]
          slot = slot.merge('possible' => true) if site.metadata['possible_arguments']
          forwarding = site.metadata['forwarded_rest'] || site.metadata['forwarded_keywords_except']
          if forwarding && (requirement || slot.fetch('position').is_a?(Integer) || slot['default_positions']&.any? { |pos| !pos.is_a?(String) })
            arities.each_size(site, requirement, id) do |call, projection, required, origins, keywords|
              input = required && !site.metadata['uncertain_super_rest'] ? slot : slot.merge('possible' => true)
              operand = block_operand(graph, call, input, signature, projection,
                                      forwarded_keywords: keywords, default_results: default_results, target: id, **options)
              yield(*operand, required, origins) if operand
            end
            return
          end

          return unless arities.matches?(site, requirement)

          operand = block_operand(graph, site, slot, signature, default_results: default_results, target: id, **options)
          yield(*operand) if operand
        end

        def block_operand(graph, site, slot, signature = nil, projection = nil, pending: nil, forwarded_keywords: nil,
                          default_results: signature&.[]('argument_result_ids'), binding: nil, collections: false, target: nil, invocations: nil)
          if slot['keyword_rest']
            return [nil, keyword_hash_argument(site, signature.fetch('accepted_keywords'))] if collections

            return
          end

          position = slot.fetch('position')
          array_path = slot['array_path']
          keywords = site.metadata.dig('arguments', 'keywords')
          excluded = site.metadata['forwarded_keywords_except']
          receiver = fact = source = forwarded = possible_default = member_ids = default_call = deferred = nil
          step = 0
          loop do
            if (override = slot['keyword_overrides']&.[](position.to_s))
              keyword, value, default_result = override
              omitted = !excluded || excluded.include?(keyword) || (forwarded_keywords && !forwarded_keywords.include?(keyword))
              if !keywords.include?(keyword) && (site.metadata['uncertain_keyword_splat'] || site.metadata['uncertain_keyword_writes'])
                possible_default = result_from_producers(graph, default_results&.[](default_result), value, pending: pending, default_call: site)
              elsif omitted && !keywords.include?(keyword)
                receiver = "keyword_#{keyword}"
                fact = result_from_producers(graph, default_results&.[](default_result), value, pending: pending, default_call: site)
                default_call = site
                break
              end
            end
            if position.is_a?(String)
              index = position
              receiver = "keyword_#{position}"
              supplied = keywords.include?(position)
              (forwarded ||= []) << position if excluded && !excluded.include?(position)
              fact_key = 'keyword_value_facts'
            else
              index = positional_input(site, slot, signature, projection, position)
              return unless index

              if collections && packed_keyword_argument?(site, signature, index)
                fact = keyword_hash_argument(site)
                break
              end

              if index.is_a?(Hash)
                if index.key?('kind') || index['argument_result']
                  receiver = [:argument, position]
                  fact = index
                  if (key = index['argument_result'])
                    fact = argument_result(graph, site, key, pending: pending, binding: binding)
                  end
                else
                  source = index
                end
                break
              end

              supplied = index != :default
              receiver = [:argument, supplied ? index : position]
              fact_key = 'argument_value_facts'
            end
            if supplied
              if array_path && (ids = site.metadata.dig('argument_result_ids', index.to_s))
                fact, member_ids = returned_array_input(graph, ids, binding)
              else
                fact = argument_result(graph, site, index, site.metadata.dig(fact_key, index),
                                       pending: pending, binding: binding, collections: collections)
              end
              source = site.metadata['forwarded_parameters']&.[](index.to_s)
              source = nil if fact && source&.fetch('fallback', false)
              fact = slot['default'] if slot['or_default'] && !fact && !source
              break
            end

            position = slot['default_positions']&.[](step)
            unless position
              default_id, default_call = slot['deferred_default']
              default_id ||= default_results&.[](slot['default_result'])
              default_call ||= site
              if forwarded && pending && default_id && !slot['default_source']
                deferred = [default_id, default_call]
                fact = slot['default']
              else
                fact = result_from_producers(graph, default_id, slot['default'], pending: pending, default_call: default_call)
              end
              source = slot['default_source']
              break
            end
            if position.is_a?(Array)
              position, fallback_path = position
              array_path = combined_path(fallback_path, array_path)
            end
            step += 1
          end

          fact = ValueFact.possible_receivers([fact, possible_default]) if possible_default
          if (collections || array_path) && default_call && fact&.[]('kind') == 'container' && !fact['default_collection']
            fact = fact.merge('default_collection' => default_call, 'argument_result_ids' => default_results || {})
            fact['default_target'] = target if target
          end
          if forwarded
            source = forwarded_keyword_slot(forwarded, source, fact)
            source['deferred_default'] = deferred if deferred
            source['possible'] = true if site.metadata['uncertain_super_keywords']
            fact = nil
          end
          if array_path
            source = destructured_source(source, array_path) if source
            members = default_input_values(graph, fact, invocations, binding, pending)
            member_ids = fact&.[]('argument_result_ids') || member_ids
            ids = member_ids || site.metadata['argument_result_ids']
            fact, member_source = destructured_input(
              graph, fact, array_path, ids,
              collections: collections, pending: pending, binding: binding, default_call: fact&.[]('default_collection'), members: members
            )
            source ||= member_source
          end
          fact = fact.merge('argument_result_ids' => member_ids) if member_ids && fact&.[]('kind') == 'container'
          if slot['possible']
            fact = fact.merge('origin' => 'possible_collection_input') if fact
            source = source.merge('possible' => true) if source
          end
          [receiver, fact, source]
        end

        def returned_array_input(graph, ids, binding)
          inputs = Array(ids).flat_map do |id|
            source = graph.unique_call_site(id)
            next [] unless source

            returned_values(graph, source, binding: binding) do |signature, _|
              next unless signature

              array = signature['returned_array']
              if !array && (items = signature['returned_arguments']).is_a?(Array)
                array = ValueFact.new(kind: :container, summary: { 'type' => 'array', 'arrays' => [items] }).to_h
              end
              [array, signature['argument_result_ids']] if array
            end
          end.uniq
          inputs.first if inputs.size == 1
        end

        def packed_keyword_argument?(site, signature, index)
          return false unless ForwardedArities.pack_keywords?(signature)

          arguments = site.metadata.fetch('arguments')
          packed_index = arguments.fetch('positional_count') + (site.metadata['dynamic_dispatch'] ? 1 : 0)
          index == packed_index && (arguments.fetch('keywords').any? || site.metadata['non_symbol_keywords'])
        end

        def keyword_hash_argument(site, excluded = [])
          metadata = site.metadata
          values = metadata.fetch('keyword_value_facts', {})
          sources = metadata.fetch('argument_result_ids', {})
          symbols = (metadata.dig('arguments', 'keywords') - excluded).to_h do |name|
            value = values[name]
            value = (value || ValueFact.unknown(:keyword_argument).to_h).merge('argument_result' => name) if sources.key?(name)
            [name, value]
          end
          entries = { 'symbol' => symbols, 'string' => metadata.fetch('keyword_string_value_facts', {}) }
          ValueFact.new(kind: :container, summary: { 'type' => 'hash', 'entries' => entries }).to_h
        end

        def destructured_input(graph, fact, path, ids, collections:, **options)
          choices = fact&.dig('summary', 'collection_choices')
          return destructured_operand(graph, fact, path, ids, **options) unless choices

          values, sources = choices.map { |choice| destructured_operand(graph, choice, path, ids, **options) }.transpose
          sources = sources.compact.flat_map { |source| source['alternatives'] || [source] }.uniq
          source = { 'alternatives' => sources.map { |input| input.merge('possible' => true) } } if sources.any?
          value = if collections && values.any? { |input| input&.[]('kind') == 'container' }
                    fact.merge('summary' => { 'collection_choices' => values })
                  else
                    ValueFact.possible_receivers(values)
                  end
          [value, source]
        end

        def destructured_operand(graph, fact, path, ids, members:, **)
          source = nil
          fact = destructured_argument(fact, path) do |parameter, remaining|
            source ||= remaining.empty? ? parameter : destructured_source(parameter, remaining)
          end
          if fact&.[]('default_input')
            fact = members&.[](fact['default_input'])
          elsif fact && (key = fact['argument_result'])
            direct = fact if fact['exact'] || fact.dig('summary', 'receiver_choices')
            fact = result_from_producers(graph, ids&.[](key), direct, **)
          end
          [fact, source]
        end

        def destructured_argument(fact, path)
          arrays = fact&.dig('summary', 'arrays')
          if path == :any
            return ValueFact.possible_receivers(arrays.flatten(1).grep(Hash)) if arrays

            return nested_receivers(fact)
          end

          fact = fact.dig('summary', 'root') || 0 if arrays
          path.each_with_index do |index, depth|
            entries = if fact.is_a?(Integer)
                        arrays[fact]
                      elsif fact && (fact['exact'] || fact['origin'] == 'container_write') && fact.dig('summary', 'type') == 'array'
                        fact.dig('summary', 'entries')&.values
                      end
            return nil unless entries

            if index.is_a?(Array)
              from_end, minimum = index
              index = [entries.size + from_end, minimum].max
            end
            fact = entries[index]
            yield fact['parameter'], path.drop(depth + 1) if fact.is_a?(Hash) && fact['parameter']
          end
          return fact if fact.is_a?(Hash)
          return unless fact.is_a?(Integer)

          ValueFact.new(kind: :container, summary: { 'type' => 'array', 'arrays' => arrays, 'root' => fact }).to_h
        end

        def nested_receivers(fact)
          return unless fact&.dig('summary', 'type') == 'array'

          pending = [fact]
          seen = {}.compare_by_identity
          while (item = pending.pop)
            next if seen[item]

            seen[item] = true
            if item.dig('summary', 'type') == 'array' && (entries = item.dig('summary', 'entries'))
              pending.concat(entries.values.compact)
            end
          end
          ValueFact.possible_receivers(seen.keys)
        end

        def combined_path(prefix, suffix)
          return :any if prefix == :any || suffix == :any

          path = [*prefix, *suffix]
          path.size > FlowInterpreter::MAX_ATOMS ? :any : path
        end

        def destructured_source(source, path)
          if (alternatives = source['alternatives'])
            projected = alternatives.filter_map { |input| destructured_source(input, path) }
            return source.merge('alternatives' => projected) if projected.any?

            return
          end

          source.merge('array_path' => combined_path(source['array_path'], path))
        end

        def forwarded_keyword_slot(positions, source, fact)
          if source && source['alternatives']
            inputs = source['alternatives'].flat_map do |input|
              slot = forwarded_keyword_slot(positions.dup, input, nil)
              slot['alternatives'] || [slot]
            end
            inputs << forwarded_keyword_slot(positions, nil, fact) if fact
            return { 'alternatives' => inputs }
          end

          if source && source['parameter_owner']
            return { 'alternatives' => [forwarded_keyword_slot(positions, nil, fact), source.merge('possible' => true)] }
          end

          slot = { 'position' => positions.shift }
          if source
            position = source.fetch('position')
            positions << (source['array_path'] ? [position, source['array_path']] : position)
            positions.concat(source.fetch('default_positions', []))
            slot.merge!(source.slice('default', 'default_result', 'default_source', 'keyword_overrides', 'trailing', 'possible'))
          elsif fact
            slot['default'] = fact
          end
          slot['default_positions'] = positions.uniq if positions.any?
          slot
        end

        def positional_input(site, slot, signature, projection, position)
          from_end = position.negative?
          bound_receiver = site.metadata['unbound_receiver'] && site.message == 'bind_call' ? 1 : 0
          offset = bound_receiver + (site.metadata['dynamic_dispatch'] ? 1 : 0)
          arguments = site.metadata.fetch('arguments')
          count = ForwardedArities.positional_count(site, signature)
          if projection
            count += projection.size_delta
            separated_keywords = site.metadata['zsuper'] && signature&.fetch('accepts_keywords', false)
            known = signature&.fetch('complete', false) && bound_receiver.zero? && (separated_keywords || arguments.fetch('keywords').empty?)
            return if known && !(signature.fetch('minimum_positionals')..signature['maximum_positionals']).cover?(count)
          end
          position += count if position.negative?
          last = count - slot.fetch('trailing', 0)
          return :default unless position >= slot.fetch('leading', 0) && position < last
          return :default if slot['presence_index'] && position == slot['position'] && slot['presence_index'] >= last

          index = position + offset
          projection ? projection.input(index, from_end: from_end) : index
        end

        def operand_conversion(graph, site, receiver, fact, index, message = 'to_proc')
          conversion = derived_protocol_site(site, message, receiver, index: index + 1, receiver_fact: fact)
          return [] if conversion.receiver_kind == :unknown

          if conversion.receiver_kind == :instance
            owners = conversion.metadata['receiver_candidates']
            type = message == 'to_s' ? 'String' : 'Proc'
            return [] if owners.all? { |owner| native_type?(graph, owner, type) }
          end
          return [conversion] if message == 'to_s'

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
