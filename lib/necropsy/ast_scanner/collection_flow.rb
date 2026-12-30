# frozen_string_literal: true

module Necropsy
  class AstScanner
    class CollectionFlow
      LAZY_TRANSFORMS = %w[
        collect collect_concat compact drop drop_while eager enum_for filter filter_map find_all flat_map
        grep grep_v map reject select take take_while to_enum uniq with_index
      ].to_set.freeze
      ITERATION_LIMITS = %w[cycle drop each_cons each_slice first max max_by min min_by take].to_set.freeze
      SUPER_RESULTS = %w[super_node forwarding_super_node].freeze
      TABLE_CHANGES = %w[extend singleton_class define_singleton_method instance_eval instance_exec].freeze

      def initialize(custom_nil_splat:)
        @custom_nil_splat = custom_nil_splat
        @sources = {}.compare_by_identity
        @argument_reads = []
        @reads = []
        @lazy = []
        @escaped = {}.compare_by_identity
        @open = {}.compare_by_identity
        @incomplete = {}.compare_by_identity
      end

      def literal_owner(node, fact)
        return 'Range' if literal_range(node)

        case node
        when Prism::ArrayNode then 'Array'
        when Prism::HashNode then 'Hash'
        else
          return unless fact&.kind == :container && fact.exact && !@escaped[fact]

          RubyProtocols::CONTAINER_OWNERS[fact.summary&.fetch('type', nil)]
        end
      end

      def escape(node, fact, effect: node)
        key = source_key(node, fact)
        key ||= fact if fact&.kind == :container
        @escaped[key] ||= node || true if key
        record_element_write(key, effect) if key && effect && (fact&.origin == 'call_result' || @joins&.key?(fact))
      end

      def escaped_before?(fact, node)
        @escaped.key?(fact) && !@escaped[fact].equal?(node)
      end

      def record_join(result, inputs)
        return unless inputs.any? do |value|
          value.conversion_source? || value.exact_instance_types? || value.exact_class_object? || value.kind == :container ||
          SUPER_RESULTS.include?(value.origin) || @joins&.key?(value)
        end

        @joins ||= {}.compare_by_identity
        if (previous = @joins[result])
          previous.concat(inputs)
        else
          @joins[result] = inputs
        end
      end

      def alternatives(fact)
        return unless @joins&.key?(fact)

        pending = @joins.fetch(fact).dup
        seen = {}.compare_by_identity
        values = []
        while (input = pending.pop)
          next if seen.key?(input)

          seen[input] = true
          children = @joins[input]
          children ? pending.concat(children) : values << input
        end
        values
      end

      def possible_instances(fact)
        inputs = alternatives(fact)
        return unless inputs

        owners = inputs.select(&:exact_instance_types?).flat_map(&:values)
        ValueFact.instance_types(owners, origin: :possible_collection_input).to_h if owners.any?
      end

      def possible_receivers(fact)
        inputs = alternatives(fact)
        return unless inputs

        ValueFact.possible_receivers(inputs.filter_map { |input| input.to_h if input.exact_instance_types? || input.exact_class_object? })
      end

      def record_syntax_read(node, fact, &emit)
        key = source_key(node, fact)
        (@possible_reads ||= []) << fact if captured_read?(node) && fact&.kind == :container
        (@syntax_reads ||= []) << [key, captured_read?(node), emit] if key
      end

      def possible_read(node, context)
        key = contained_key(node, context.flow_result&.fact_for(node))
        (@possible_reads ||= []) << key if key
      end

      def record_block_result(block, context)
        possible_read(block.body.body.last, context) if block.body.is_a?(Prism::StatementsNode)
      end

      def convert_result(node, fact, message, possible)
        key = source_key(node, fact)
        return unless key

        @result_conversions ||= {}.compare_by_identity
        conversions = (@result_conversions[key] ||= {})
        conversions[message] = possible ? 'possible' : 'direct' unless conversions[message] == 'direct'
      end

      def record_parameter_return(fact, slot, signature, possible:)
        (@parameter_returns ||= {}.compare_by_identity)[fact] = [slot, signature, possible]
      end

      def record_returned_calls(caller_id, result, fallback: nil)
        return unless @results

        choices = alternatives(result)
        [result, *choices, fallback].each do |fact|
          producers = @results[fact]
          next unless producers

          mode = choices || fact.equal?(fallback) || producers.is_a?(Array) ? 'possible' : 'direct'
          Array(producers).each do |site|
            site.metadata['returned_value'] = mode if site.caller_id == caller_id && site.receiver_kind != :super
          end
        end
      end

      def record_splat_result(metadata, position, node, fact)
        return unless node && fact

        if fact.origin == 'call_result'
          metadata['uncertain_splat_result'] = true if @escaped[fact] || @used_results&.key?(fact) || captured_read?(node)
          record_argument_result(metadata, position, node, fact)
        elsif fact.exact_instance_types? || fact.exact_class_object? || (fact.kind == :nil && @custom_nil_splat)
          record_argument_source(metadata, position, [node, fact])
        end
      end

      def record_splat_conversion(operand, fact, site)
        (@splat_ids ||= {})[[operand, fact]] = site.call_site_id
      end

      def element_value(node, context, metadata)
        fact = context.argument_fact(node) || context.flow_result&.conversion_facts&.[](node)
        return fact.to_h if fact&.exact_instance_types? || fact&.exact_class_object?
        return if fact&.exact

        value = possible_receivers(fact) || ValueFact.unknown(:element_write).to_h
        if (source = source_key(node, fact))
          key = metadata['argument_result_ids']&.find { |_, input| input.equal?(source) }&.first
          value['argument_result'] = key || record_argument_source(metadata, "item:#{node.location.start_offset}", source)
        end
        value
      end

      def record_argument_result(metadata, position, node, fact)
        key = source_key(node, fact)
        record_argument_source(metadata, position, key) if key
        if node.is_a?(Prism::LocalVariableReadNode) && (fact&.origin == 'call_result' || @joins&.key?(fact))
          reads = metadata['argument_element_reads'] ||= {}
          (@argument_element_reads ||= {}.compare_by_identity)[metadata] = reads
          reads[position.to_s] = [element_order(node.location), captured_read?(node), fact]
        else
          metadata['argument_element_reads']&.delete(position.to_s)
        end
        position if key
      end

      def record_argument_source(metadata, position, key)
        unless metadata.key?('argument_result_ids')
          metadata['argument_result_ids'] = {}
          (@argument_results ||= []) << metadata['argument_result_ids']
        end
        metadata['argument_result_ids'][position.to_s] = key
        position
      end

      def record_container(node, context)
        flow = context.flow_result
        container = flow&.fact_for(node) || node
        node.elements.each do |element|
          value = element.is_a?(Prism::AssocNode) ? element.value : element
          key = contained_key(value, flow&.fact_for(value))
          next unless key

          @contents ||= {}.compare_by_identity
          (@contents[container] ||= []) << key
        end
        (@possible_reads ||= []) << container if context.current_method_name && flow&.return_fact.equal?(container)
      end

      def splat_variants(arguments, context)
        return if arguments.empty? || !context.flow_result || !(@joins || context.flow_result.literal_containers)

        reads = nil
        arguments.each do |arg|
          if arg.is_a?(Prism::SplatNode)
            record_splat_read(reads ||= {}.compare_by_identity, context, arg.expression)
          elsif arg.is_a?(Prism::KeywordHashNode)
            arg.elements.each do |pair|
              record_splat_read(reads ||= {}.compare_by_identity, context, pair.value) if pair.is_a?(Prism::AssocSplatNode)
            end
          end
        end
        return if !reads || reads.empty?

        variants = [{}]
        reads.each do |fact, operands|
          choices = alternatives(fact) || [fact]
          choices << ValueFact.unknown(:empty_splat) if fact.origin == 'container_write'
          next if choices.empty? || choices.size > FlowInterpreter::MAX_ATOMS
          break if variants.size * choices.size > FlowInterpreter::MAX_ATOMS**2

          variants = variants.flat_map { |values| choices.map { |choice| values.merge(operands.to_h { |read| [read, choice] }) } }
        end
        variants unless variants.first.empty?
      end

      def expanded_arguments(node, context, &)
        arguments = node.arguments&.arguments
        return EMPTY_ARGUMENT_NODES unless arguments

        arguments = expand_splats(arguments, context, &) if arguments.any?(Prism::SplatNode)
        keywords = arguments.last
        return arguments unless keywords.is_a?(Prism::KeywordHashNode) && keywords.elements.any?(Prism::AssocSplatNode)

        arguments[0...-1] << keywords.copy(elements: expand_keywords(keywords.elements, context, &))
      end

      def record_arguments(node, context, site = nil, expanded = nil)
        offset = site&.metadata&.fetch('dynamic_dispatch', false) ? 1 : 0
        collection = site && %w[chain zip].include?(site.message) && !site.metadata['finite_dynamic_dispatch']
        arguments = collection ? expanded : node.arguments&.arguments
        return unless arguments

        record_argument_element_offsets(site.metadata, node) if site && @argument_element_reads
        arguments.each_with_index do |argument, index|
          fact = context.flow_result&.fact_for(argument)
          key = source_key(argument, fact)
          if collection && index >= offset && key && !@joins&.key?(key) && !captured_read?(argument)
            @argument_reads << [key, site, index - offset]
          else
            escape(argument, fact, effect: node)
          end
        end
        return unless collection

        site.metadata['collection_argument_sizes'] = arguments.drop(offset).map do |argument|
          collection_argument_size(argument)
        end
      end

      def record_call(node, context, site, receiver_fact)
        result = receiver_fact&.origin == 'call_result' || @joins&.key?(receiver_fact)
        if result
          (@used_results ||= {}.compare_by_identity)[receiver_fact] = true if node.receiver.is_a?(Prism::LocalVariableReadNode)
          if site && (index = element_index(node, context)) &&
             (receiver_fact.origin == 'call_result' || receiver_fact.origin == 'invocation_result' ||
               (index.is_a?(Array) && alternatives(receiver_fact).any? { |choice| choice.origin == 'call_result' }))
            site.metadata['element_index'] = index
            record_argument_source(site.metadata, 'receiver:element', receiver_fact)
            (@element_reads ||= []) << [receiver_fact, node, site]
          end
          if %w[new allocate].include?(site&.message)
            record_argument_source(site.metadata, 'receiver:class', receiver_fact)
            choices = possible_receivers(receiver_fact)
            site.metadata['constructor_choices'] = choices if choices
          elsif site && site.receiver_kind == :unknown && !site.metadata['element_index']
            record_receiver_result(site, receiver_fact)
          end
        end
        if result || @parameter_returns&.key?(receiver_fact)
          if %i[method public_method].include?(node.name) && (bound = context.flow_result&.fact_for(node))&.kind == :callable_set
            (@bound_collections ||= {}.compare_by_identity)[bound] = receiver_fact
          end
          record_collection_edit(receiver_fact, node, site, context)
        elsif receiver_fact&.origin == 'reflection' && site&.bound_method_invocation?
          (@bound_calls ||= []) << [receiver_fact, site]
          messages = receiver_fact.values
          messages.each do |message|
            next unless FlowInterpreter.mutating_method?(message.to_sym)

            edit = collection_edit(node, site, context, message) { |arg| element_value(arg, context, site.metadata) }
            (@bound_writes ||= []) << [receiver_fact, node, edit && [site, edit, true]]
            break if edit
          end
        end
        invocation = receiver_fact&.origin == 'literal_callable' && FlowInterpreter::LAMBDA_CALLS.include?(node.name)
        if site && !invocation && !node.attribute_write? && (key = source_key(node, context.flow_result&.fact_for(node)))
          record_producer(key, site)
        end
        if (receiver_fact&.kind == :container || node.receiver.is_a?(Prism::ArrayNode) || node.receiver.is_a?(Prism::HashNode)) &&
           !RubyProtocols::PASSIVE_ENUMERATOR_READS.include?(site&.message)
          (@possible_reads ||= []) << (receiver_fact || node.receiver)
        end
        if site && (RubyProtocols::ENUMERATOR_READS.include?(site.message) || site.metadata['enumerator_alias'])
          possible = possible_instances(receiver_fact)
          site.metadata['possible_collection_receiver'] = possible if possible
          if site.metadata['core_container'] && %w[chain lazy zip].include?(site.message)
            size = literal_array_size(node.receiver) || literal_range_size(node.receiver)
            site.metadata['collection_receiver_size'] = size unless size.nil?
          end
          record_enumerator(node, context, site, receiver_fact)
        elsif (key = source_key(node.receiver, receiver_fact))
          @escaped[key] ||= node.receiver if FlowInterpreter::MUTATING_CALLS.include?(node.name) || node.name.end_with?('!')
          if RubyProtocols::PASSIVE_ENUMERATOR_READS.include?(site&.message)
            @reads << [key, site, captured_read?(node.receiver)]
          else
            @open[key] = true if TABLE_CHANGES.include?(site&.message)
            (@possible_reads ||= []) << key
          end
        end
      end

      def record_producer(key, site)
        @results ||= {}.compare_by_identity
        previous = @results[key]
        @results[key] = previous ? Array(previous) << site : site
        return unless key.is_a?(ValueFact) && key.origin == 'invocation_result'

        @joins.fetch(key).each { |input| @results[input] ||= site if input.origin == 'call_result' }
      end

      def conditional_flow(flow, repeating: false)
        previous = @conditional_flow
        previous_repeat = @repeating_flow
        @conditional_flow = flow
        @repeating_flow = flow if repeating
        yield
      ensure
        @conditional_flow = previous
        @repeating_flow = previous_repeat
      end

      def opaque_element_write(node, receiver, context)
        fact = context.flow_result&.fact_for(receiver)
        record_element_write(fact, node) if fact&.origin == 'call_result' || @joins&.key?(fact) || @parameter_returns&.key?(fact)
      end

      def link_reads
        @result_conversions&.each do |key, conversions|
          producers = @results&.[](key)
          modes = producers.is_a?(Array) ? conversions.transform_values { 'possible' } : conversions
          Array(producers).each { |producer| producer.metadata['result_conversions'] = modes }
        end
        @bound_calls&.each do |method, site|
          receiver = @bound_collections&.[](method)
          record_receiver_result(site, receiver) if receiver
        end
        @argument_results&.each do |arguments|
          arguments.transform_values! { |key| argument_sources(key) }.compact!
        end
        @bound_writes&.each do |method, node, edit|
          receiver = @bound_collections&.[](method)
          record_element_write(receiver, node, edit) if receiver
        end
        @element_writes&.each_value do |writes|
          writes.sort_by! { |location,| element_order(location) } if writes.size > 1
        end
        link_parameter_returns if @parameter_returns
        link_argument_element_reads if @argument_element_reads
        link_element_reads if @element_reads && (@element_writes || @opaque_element_writes)
        return if @sources.empty?

        link_lazy_transforms if @lazy.any?
        @syntax_reads&.each do |key, captured, emit|
          @reads << [key, emit.call, captured] if @sources.key?(key)
        end
        if @incomplete.any?
          @sources.each_value do |source, _, flow|
            source.metadata['enumerator_consumption_unknown'] = true if @incomplete[flow]
          end
        end
        reads = @reads.filter_map do |fact, reader, captured|
          source, = @sources[fact]
          next unless source || @joins&.key?(fact)

          uncertain = !source || captured || @open[fact] || @escaped[fact]
          reader.metadata['receiver_call_site_id'] = source.call_site_id unless uncertain
          reader.metadata['empty_iteration'] = true if RubyProtocols::PASSIVE_ENUMERATOR_READS.include?(reader.message)
          next if reader.metadata['empty_iteration'] || RubyProtocols.deferred_enumerator?(reader)

          [fact, uncertain]
        end
        reads.each { |fact, uncertain| mark_chain(fact, 'enumerator_consumed', uncertain: uncertain) }
        @argument_reads.each do |key, site, index|
          source, = @sources[key]
          next unless source && source.caller_id == site.caller_id

          if @open[key]
            @escaped[key] = true
            next
          end

          (site.metadata['collection_argument_source_ids'] ||= {})[index.to_s] = source.call_site_id unless @escaped[key]
        end
        @escaped.each_key { |key| mark_chain(key, 'enumerator_escaped') }
        @possible_reads&.each { |key| mark_chain(key, 'enumerator_escaped') }
      end

      private

      def element_order(location)
        [location.end_offset, -location.start_offset]
      end

      def record_argument_element_offsets(metadata, node)
        if (reads = metadata['argument_element_reads'])
          order = element_order(node.location)
          order[0] = node.block.location.start_offset if node.block.is_a?(Prism::BlockNode)
          reads.each_value { |read| read[0] = order }
        end
        fallback = metadata['unexpanded_positional_arguments']
        record_argument_element_offsets(fallback, node) if fallback
        metadata['conversion_arguments']&.each { |variant| record_argument_element_offsets(variant, node) }
      end

      def link_argument_element_reads
        earliest = {}.compare_by_identity
        histories = {}.compare_by_identity
        referenced = Set.new
        @argument_element_reads.each do |metadata, reads|
          reads.delete_if do |position, (order, captured, fact)|
            ids = metadata.dig('argument_result_ids', position)
            next true unless ids

            first = earliest.fetch(fact) do
              sources = alternatives(fact) || [fact]
              earliest[fact] = sources.filter_map do |source|
                earliest.fetch(source) { earliest[source] = collect_argument_element_history(source, histories) }
              end.min
            end
            next true unless first && (captured || (first <=> order).negative?)

            referenced.merge(Array(ids))
            reads[position] = [order, captured]
            false
          end
          metadata.delete('argument_element_reads') if reads.empty?
        end
        # Share one ordered history across reads of each producer's value.
        histories.each do |producer, (writes, opaque)|
          next unless referenced.include?(producer.call_site_id)

          offsets = writes.map { |location,| element_order(location) }
          (producer.metadata['argument_result_ids'] ||= {})['element:argument:writes'] = element_write_ids(writes) if writes.any?
          producer.metadata['argument_element_history'] = [offsets, opaque]
        end
      end

      def collect_argument_element_history(fact, histories)
        writes = @element_writes&.[](fact) || []
        opaque = @opaque_element_writes&.[](fact)
        return unless writes.any? || opaque

        Array(@results&.[](fact)).each do |producer|
          if (previous = histories[producer])
            combined = (previous.first + writes).uniq { |_, mutation| mutation.call_site_id }
            combined.sort_by! { |location,| element_order(location) }
            histories[producer] = [combined, [previous.last, opaque].compact.min]
          else
            histories[producer] = [writes, opaque]
          end
        end
        first_write = element_order(writes.first.first) if writes.any?
        [first_write, opaque && [opaque, 0]].compact.min
      end

      def record_receiver_result(site, receiver)
        record_argument_source(site.metadata, 'receiver:result', receiver)
        choices = possible_receivers(receiver)
        site.metadata['receiver_choices'] = choices if choices
      end

      def record_collection_edit(receiver, node, site, context)
        name = site&.message&.to_sym || node.name
        return unless FlowInterpreter.mutating_method?(name) || FlowInterpreter::SEND_CALLS.include?(name)

        edit = site && collection_edit(node, site, context, site.message) { |arg| element_value(arg, context, site.metadata) }
        if edit
          possible = site.metadata['finite_dynamic_dispatch'] || @conditional_flow.equal?(context.flow_result) || @joins&.key?(receiver)
          record_element_write(receiver, node, [site, edit, possible])
          return unless node.block || @repeating_flow.equal?(context.flow_result)
        end
        record_element_write(receiver, node)
      end

      def record_element_write(fact, node, edit = nil)
        if (choices = alternatives(fact))
          return choices.each { |source| record_element_write(source, node, edit) }
        end
        return unless fact.origin == 'call_result' || @parameter_returns&.key?(fact)

        if edit
          writes = ((@element_writes ||= {}.compare_by_identity)[fact] ||= [])
          return writes << [node.location, *edit]
        end

        offset = node.location.end_offset
        @opaque_element_writes ||= {}.compare_by_identity
        previous = @opaque_element_writes[fact]
        @opaque_element_writes[fact] = offset if !previous || previous > offset
      end

      def link_parameter_returns
        @parameter_returns.each do |fact, (slot, signature, possible)|
          writes = @element_writes&.[](fact)
          slot['opaque_element_write'] = true if @opaque_element_writes&.key?(fact) || writes.to_a.size > FlowInterpreter::MAX_ATOMS
          next unless writes&.any?

          ids = signature['argument_result_ids'] ||= {}
          key = "return:element:writes:#{ids.size}"
          slot['element_writes'] = key
          ids[key] = element_write_ids(writes, possible: possible)
        end
      end

      def element_write_ids(writes, possible: false)
        writes.map do |_, mutation, edit, conditional|
          mutation.metadata['element_write'] = edit
          mutation.metadata['possible_element_write'] = true if possible || conditional
          mutation.call_site_id
        end
      end

      def link_element_reads
        @element_reads.each do |fact, node, site|
          sources = if fact.origin == 'invocation_result'
                      @joins.fetch(fact)
                    elsif site.metadata['element_index'].is_a?(Array)
                      alternatives(fact)
                    end
          if sources
            writes = sources.flat_map { |source| @element_writes&.[](source) || [] }.uniq { |_, mutation| mutation.call_site_id }
            opaque = sources.filter_map { |source| @opaque_element_writes&.[](source) }.min
          else
            writes = @element_writes&.[](fact)
            opaque = @opaque_element_writes&.[](fact)
          end
          next unless writes&.any? || opaque

          captured = fact.origin == 'invocation_result' || captured_read?(node.receiver)
          # A read inside the mutation's arguments precedes the write.
          offset = node.location.end_offset
          site.metadata['opaque_element_write'] = true if captured || (opaque && opaque < offset)
          next unless writes

          prior = writes.select { |location,| captured || location.end_offset < offset }
          next if prior.empty?

          site.metadata['opaque_element_write'] = true if sources || prior.size > FlowInterpreter::MAX_ATOMS
          site.metadata.fetch('argument_result_ids')['receiver:element:writes'] = element_write_ids(prior)
        end
      end

      def collection_edit(node, site, context, message, &value)
        return if node.block && !%w[merge! update].include?(message)

        args = Array(node.arguments&.arguments)
        args = args.drop(1) if site.metadata['dynamic_dispatch']
        return if args.size > FlowInterpreter::MAX_ATOMS || args.any?(Prism::SplatNode)

        if %w[merge! update replace].include?(message) && args.one? && args.first.is_a?(Prism::CallNode) && args.first.name == :merge
          merge = args.first
          added = Array(merge.arguments&.arguments)
          return if added.size > FlowInterpreter::MAX_ATOMS

          edit = hash_edit(added, 'merge!', context, &value)
          site.metadata['possible_element_write'] = true if edit
        else
          edit = hash_edit(args, message, context, &value) || array_edit(args, message, &value)
        end
        if edit && (entries = edit['hash_entries'])
          [node.block, merge&.block].compact.each do |block|
            next unless block.is_a?(Prism::BlockNode) && block.body.is_a?(Prism::StatementsNode)

            entries << [nil, nil, value.call(block.body.body.last)]
          end
        end
        edit
      end

      def hash_edit(args, message, context)
        case message
        when '[]=', 'store'
          return unless args.size == 2 && (key = hash_key(args.first, context))

          { 'hash_entries' => [[*key, yield(args.last)]] }
        when 'replace', 'merge!', 'update'
          return if message == 'replace' && !args.one?
          return unless args.all? { |arg| arg.is_a?(Prism::HashNode) || arg.is_a?(Prism::KeywordHashNode) }
          return if args.sum { |arg| arg.elements.size } > FlowInterpreter::MAX_ATOMS

          entries = []
          args.each do |arg|
            arg.elements.each do |pair|
              return nil unless pair.is_a?(Prism::AssocNode) && (key = hash_key(pair.key, context))

              entries << [*key, yield(pair.value)]
            end
          end
          { 'hash_entries' => entries }
        end
      end

      def array_edit(args, message, &)
        return if args.any?(Prism::KeywordHashNode)

        key = args.first.value if args.first.is_a?(Prism::IntegerNode)
        case message
        when 'clear' then { 'replace' => [] } if args.empty?
        when 'reverse!' then { 'reverse' => true } if args.empty?
        when '[]='
          { 'store' => key, 'value' => yield(args.last) } if args.size == 2 && key && key.abs <= FlowInterpreter::MAX_ATOMS
        when '<<', 'append', 'push'
          { 'append' => args.map(&) } if message != '<<' || args.one?
        when 'prepend', 'unshift'
          { 'prepend' => args.map(&) }
        when 'pop', 'shift', 'rotate!'
          count = args.empty? ? 1 : key
          { message => count } if args.size <= 1 && count && (count >= 0 || message == 'rotate!')
        when 'delete_at'
          { 'delete_at' => key } if args.one? && key
        when 'insert'
          { 'insert' => key, 'values' => args.drop(1).map(&) } if key && key.abs <= FlowInterpreter::MAX_ATOMS && args.size > 1
        when 'replace', 'concat'
          if args.one? && args.first.is_a?(Prism::ArrayNode) && !args.first.contains_splat? && args.first.elements.size <= FlowInterpreter::MAX_ATOMS
            operation = message == 'replace' ? 'replace' : 'append'
            { operation => args.first.elements.map(&) }
          end
        end
      end

      def element_index(node, context)
        case node.name
        when :first, :last
          (node.name == :first ? 0 : -1) unless node.arguments
        when :[], :at, :dig, :fetch
          arguments = node.arguments&.arguments
          return unless arguments&.one?

          key = arguments.first
          return key.value if key.is_a?(Prism::IntegerNode)

          hash_key(key, context) unless node.name == :at
        end
      end

      def hash_key(node, context)
        case node
        when Prism::SymbolNode then ['symbol', [node.unescaped]] if node.unescaped.valid_encoding?
        when Prism::StringNode then ['string', [node.unescaped]] if node.unescaped.valid_encoding?
        else
          fact = context.argument_fact(node)
          return ['string', nil] if fact&.kind == :string_set

          return [nil, nil] if node.is_a?(Prism::LocalVariableReadNode) && fact&.kind == :unknown
          return unless fact&.kind == :symbol_set && fact.exact && !fact.nilable
          return unless fact.values.size.between?(1, FlowInterpreter::MAX_ATOMS) && fact.values.all?(&:valid_encoding?)

          ['symbol', fact.values]
        end
      end

      def contained_key(node, fact)
        return fact || node if fact&.kind == :container || node.is_a?(Prism::ArrayNode) || node.is_a?(Prism::HashNode)

        source_key(node, fact)
      end

      def argument_sources(key)
        return @splat_ids&.[](key) if key.is_a?(Array)

        producers = @results&.[](key)
        choices = alternatives(key)
        return producers&.call_site_id unless choices || producers.is_a?(Array)

        ids = Array(producers).map(&:call_site_id)
        choices&.each do |choice|
          Array(@results&.[](choice)).each { |site| ids << site.call_site_id }
        end
        ids.uniq unless ids.empty?
      end

      def source_key(node, fact)
        return fact if fact&.origin == 'call_result' || SUPER_RESULTS.include?(fact&.origin) || @joins&.key?(fact)

        node if !fact && node.is_a?(Prism::CallNode)
      end

      def captured_read?(node)
        node.is_a?(Prism::LocalVariableReadNode) && node.depth.positive?
      end

      def literal_array_size(node)
        return unless node.is_a?(Prism::ArrayNode) && !node.contains_splat?

        node.elements.size
      end

      def literal_range(node)
        node = node.body.body.first if node.is_a?(Prism::ParenthesesNode) && node.body.is_a?(Prism::StatementsNode) && node.body.body.one?
        node if node.is_a?(Prism::RangeNode)
      end

      def literal_range_size(node)
        range = literal_range(node)
        return unless range&.left.is_a?(Prism::IntegerNode) && range.right.is_a?(Prism::IntegerNode)

        [range.right.value - range.left.value + (range.exclude_end? ? 0 : 1), 0].max
      end

      def record_splat_read(reads, context, operand)
        fact = context.flow_result.fact_for(operand)
        changed = fact&.origin == 'container_write' && (fact.summary['type'] == 'hash' || @escaped.key?(fact))
        (reads[fact] ||= []) << operand if changed || @joins&.key?(fact)
      end

      def expand_splats(arguments, context, &mutable_splat)
        arguments.flat_map do |argument|
          next argument unless argument.is_a?(Prism::SplatNode)

          fact = context.argument_fact(argument.expression)
          if (fact&.kind == :nil && !@custom_nil_splat) || fact&.origin == 'empty_splat'
            yield :positional
            next []
          end
          array = literal_container(argument.expression, context, Prism::ArrayNode)
          next argument unless array

          yield :positional unless array.equal?(argument.expression)
          array.contains_splat? ? expand_splats(array.elements, context, &mutable_splat) : array.elements
        end
      end

      def expand_keywords(elements, context, &mutable_splat)
        elements.flat_map do |element|
          next element unless element.is_a?(Prism::AssocSplatNode)

          hash = literal_container(element.value, context, Prism::HashNode)
          next element unless hash

          yield :keyword unless hash.equal?(element.value)
          expand_keywords(hash.elements, context, &mutable_splat)
        end
      end

      def literal_container(expression, context, type)
        return expression if expression.is_a?(type)

        fact = context.argument_fact(expression)
        return unless fact&.readable_container? && !@escaped[fact]

        literal = context.flow_result&.literal_containers&.[](fact)
        literal if literal.is_a?(type)
      end

      def collection_argument_size(node)
        return false if %i[integer_node float_node rational_node imaginary_node nil_node true_node false_node symbol_node].include?(node.type)

        literal_array_size(node)
      end

      def link_lazy_transforms
        consumers = {}.compare_by_identity
        @reads.each do |key, reader, _, result|
          (consumers[key] ||= []) << [reader, result] if result
        end
        while (key = @lazy.pop)
          consumers.delete(key)&.each do |reader, result|
            reader.metadata['lazy_transform'] = true
            @sources[result] ||= [reader, key]
            @lazy << result unless reader.message == 'eager'
          end
        end
      end

      def record_enumerator(node, context, site, receiver_fact)
        flow = context.flow_result
        receiver = source_key(node.receiver, receiver_fact) || node.receiver
        record_iteration_limit(site, node)
        deferred = RubyProtocols.deferred_enumerator?(site)
        if (site.metadata['enumerator_methods'] || !site.metadata['finite_dynamic_dispatch']) && (deferred || lazy_transform?(site))
          result = flow&.fact_for(node)
          key = result&.origin == 'call_result' ? result : node
          bounded_flow = flow if flow&.issues&.include?('step_budget')
          @sources[key] = [site, receiver, bounded_flow] if deferred
          @lazy << key if site.message == 'lazy'
          escape(node, result) if context.current_method_name && result && flow.return_fact.equal?(result)
          @escaped[flow.return_fact] = true if context.current_method_name && flow && @joins&.key?(flow.return_fact)
        end
        if receiver_fact&.origin == 'call_result' || receiver.is_a?(Prism::CallNode) || @joins&.key?(receiver)
          captured = captured_read?(node.receiver)
          @reads << [receiver, site, captured, key]
        elsif !deferred && !receiver_fact && receiver.is_a?(Prism::LocalVariableReadNode) && flow&.issues&.include?('step_budget')
          @incomplete[flow] = true
        end
      end

      def lazy_transform?(site)
        LAZY_TRANSFORMS.include?(site.message) || (site.message == 'zip' && %w[none nil].include?(site.metadata['block_kind']))
      end

      def record_iteration_limit(site, node)
        return unless ITERATION_LIMITS.include?(site.message)

        count = node.arguments&.arguments&.[](site.metadata['dynamic_dispatch'] ? 1 : 0)
        return unless count.is_a?(Prism::IntegerNode)

        if count.value.negative? || (count.value.zero? && site.message != 'drop')
          site.metadata['empty_iteration'] = true
        elsif %w[first take].include?(site.message)
          site.metadata['collection_iteration_limit'] = count.value
        end
      end

      def mark_chain(key, flag, uncertain: false)
        while key
          @contents&.delete(key)&.each { |member| mark_chain(member, 'enumerator_escaped') }
          if (inputs = alternatives(key))
            inputs.each { |input| mark_chain(input, flag, uncertain: true) }
            break
          end
          source, key = @sources[key]
          break if !source || source.metadata[flag] || source.metadata['empty_iteration']

          factory = source.metadata['enumerator_methods']
          if source.metadata.key?('collection_argument_sizes') || (factory && (uncertain || source.metadata['receiver_call_site_id']))
            source.metadata[uncertain ? 'enumerator_escaped' : flag] = true
            break
          end

          source.metadata[flag] = true
        end
      end
    end
  end
end
