# frozen_string_literal: true

require_relative '../ruby_protocols'

module Necropsy
  module Graph
    # Owns Ruby's receiver lookup and static dispatch candidate rules.
    #
    # CallGraph remains the public facade, while this object owns the mutable
    # lookup caches and all CHA/RTA candidate derivation. The graph is kept as
    # a context so definition and blocker state remain in their existing
    # boundaries without duplicating them here.
    class RubyDispatch
      CORE_PARENTS = {
        'Class' => 'Module', 'Module' => 'Object', 'Object' => 'BasicObject', 'Array' => 'Object', 'Hash' => 'Object',
        'Range' => 'Object', 'Enumerator' => 'Object', 'Enumerator::Chain' => 'Enumerator', 'Enumerator::Lazy' => 'Enumerator'
      }.freeze
      CORE_TABLES = %w[Class Module Object Kernel BasicObject].freeze

      attr_reader :graph, :resolution_cache_hits, :resolution_cache_misses

      def initialize(graph, test: false)
        @graph = graph
        @test_class_infos = graph.class_infos.transform_values(&:for_test) if test
        @resolution_cache_hits = 0
        @resolution_cache_misses = 0
        reset!
      end

      def reset!
        @method_nodes = nil
        @nodes_by_name = nil
        @runtime_nodes_by_name = nil
        @descendants = {}
        @dispatch_cache = {}
        @lookup_chain_cache = {}
        @singleton_lookup_chain_cache = {}
        @core_tables = {}
        @owner_ancestor_cache = {}
        @flow_lookup_cache = {}
        @enumerator_receivers = {}
        @rta_instantiated_owner_cache = {}
        @other_method_tables = {}
        @virtual_self_scopes = {}
        @constructor_super_calls = nil
        @initializer_receivers = nil
        @singleton_module_hosts = {}
      end

      def nodes
        graph.nodes
      end

      def class_infos
        @test_class_infos || graph.class_infos
      end

      def method_signatures
        graph.method_signatures
      end

      def instantiated_classes
        graph.instantiated_classes
      end

      def ambiguity_limit
        graph.ambiguity_limit
      end

      def method_nodes
        @method_nodes ||= nodes.values.select(&:method?)
      end

      def nodes_by_name
        @nodes_by_name ||= method_nodes.group_by(&:name).freeze
      end

      def class_info(owner)
        class_infos[owner]
      end

      def descendants_of(owner)
        @descendants[owner] ||= begin
          descendants = []
          queue = class_infos.key?(owner) ? [owner] : []
          seen = Set.new
          head = 0
          while head < queue.length
            candidate = queue.fetch(head)
            head += 1
            next unless seen.add?(candidate)

            descendants << candidate
            queue.concat(direct_subclasses.fetch(candidate, []))
          end
          descendants.freeze
        end
      end

      def modules_for(owner)
        info = class_info(owner)
        return [] unless info

        (info.prepends + info.includes + info.extends).uniq
      end

      def test_mixin_messages
        mixins = Set.new
        graph.class_infos.each_value do |info|
          next unless info.test_relations

          info.test_relations.values.flatten.each { |name| mixins.merge(cached_lookup_chain(name)) }
        end
        method_nodes.each_with_object(Set.new) do |node, messages|
          messages << node.name if node.kind == :instance_method && mixins.include?(node.owner)
        end
      end

      def other_method_tables(owner, kind, relationship)
        @other_method_tables[[owner, kind, relationship]] ||= build_other_method_tables(owner, kind, relationship).freeze
      end

      def candidate_nodes(message, domain: nil)
        index = domain&.to_sym == :runtime ? runtime_nodes_by_name : nodes_by_name
        index.fetch(message, [])
      end

      def uncertain_constructor_initializers(site)
        initializer_receivers.flat_map do |owner, targets|
          calls = constructor_delegations(site, owner, explicit_receiver: true)
          next targets unless calls

          targets.reject { |target| calls.all? { |call| arity_target_rejected?(call, target) } }
        end.uniq(&:graph_id)
      end

      def ambiguous_fallback_candidates(message, domain: nil)
        candidates = candidate_nodes(message, domain: domain)
        return candidates if candidates.one?
        return [] if candidates.size > ambiguity_limit

        candidates
      end

      def ambiguity_exceeded?(message, domain: nil)
        candidate_nodes(message, domain: domain).size > ambiguity_limit
      end

      def ambiguous_resolution?
        ambiguity_limit > 1
      end

      def owner_reachable_from_ancestor?(owner, ancestor)
        key = [owner, ancestor]
        return @owner_ancestor_cache[key] if @owner_ancestor_cache.key?(key)

        @owner_ancestor_cache[key] = descendants_of(ancestor).any? do |descendant|
          cached_lookup_chain(descendant).include?(owner)
        end
      end

      def resolve_call_site(site, rta: false)
        return method_lookup(site).targets if !rta || site.direct_lookup?

        rta_candidates_for_receiver(site).select { |node| rta_candidate?(node, site) }
      end

      def cha_method_lookup(site)
        primary = method_lookup(site)
        return primary if primary.complete? || site.direct_lookup?
        return primary if primary.reason == 'constructor_result_unproven'

        lookups = case site.receiver_kind
                  when :constant
                    receiver_candidates(site).map { |owner| canonical_receiver_lookup(site, owner, :constant) }
                  when :instance
                    receiver_candidates(site).flat_map do |owner|
                      descendants_of(owner).map { |candidate| canonical_receiver_lookup(site, candidate, :instance) }
                    end
                  else
                    []
                  end
        targets = [primary, *lookups].flat_map(&:targets).uniq(&:graph_id).sort_by(&:graph_id)
        chain = [primary, *lookups].flat_map(&:lookup_chain).uniq
        incomplete_method_lookup(targets, chain, 'cha_canonical_lookup')
      end

      def residual_scope_for(site)
        if (owner = enumerator_receiver(site))
          return UnknownScope.new(scope_kind: :owner, scope_value: cached_lookup_chain(owner), match: :exact)
        end

        virtual_scope = virtual_self_scope(site)
        return virtual_scope if virtual_scope

        owners = flow_receiver_types(site, :instance_types)
        unknown_receiver = owners.nil? && site.receiver_kind == :unknown
        if unknown_receiver || overridden_unbound_lookup?(site) || unproven_constructor_receiver?(site, owners)
          return UnknownScope.new(scope_kind: :message, scope_value: site.message, match: :exact)
        end

        owners ||= receiver_candidates(site)
        owners = [nodes.exact(site.caller_id)&.owner].compact if owners.empty?
        return UnknownScope.new(scope_kind: :message, scope_value: site.message, match: :exact) if owners.empty?

        UnknownScope.new(scope_kind: :owner, scope_value: owners.sort, match: :exact)
      end

      def method_lookup(site)
        return fallback_method_lookup(site, reason: 'dynamic_message') if site.dynamic
        return physical_target_lookup(site) if physical_target_id(site)
        return initialize_method_lookup(site) if site.synthetic_initialize?
        return constructor_alias_target_lookup(site) if site.metadata['constructor_alias']
        return relative_lifecycle_lookup(site) if site.metadata['relative_lifecycle_receiver']
        return callable_method_lookup(site) if flow_callable?(site)
        if (owner = enumerator_receiver(site))
          return enumerator_method_lookup(site, owner)
        end

        if (owners = flow_receiver_types(site, :instance_types))
          return fallback_method_lookup(site, reason: 'constructor_result_unproven') if unproven_constructor_receiver?(site, owners)

          return flow_instance_method_lookup(site, owners)
        end
        if site.receiver_kind == :constant && (owners = flow_receiver_types(site, :class_object))
          return merge_flow_method_lookups(
            owners.map { |owner| canonical_receiver_lookup(site, owner, :constant, reason: 'singleton_lookup') },
            reason: site.message == 'new' ? 'flow_constructor_lookup' : 'flow_singleton_lookup'
          )
        end
        return incomplete_method_lookup([], [], 'flow_unknown_receiver') if site.metadata['flow_unknown_receiver']

        case site.receiver_kind
        when :constant
          owner = resolved_receiver_owner(site)
          ordered_method_lookup(
            site,
            singleton_dispatch_entries(owner, site.message),
            reason: 'singleton_lookup',
            completeness_entries: [[owner, '.']]
          )
        when :instance
          owner = resolved_receiver_owner(site)
          ordered_method_lookup(
            site,
            instance_lookup_entries(owner),
            reason: 'instance_lookup',
            completeness_entries: [[owner, '#']]
          )
        when :self, :implicit
          self_method_lookup(site)
        when :super
          super_method_lookup(site)
        else
          fallback_method_lookup(site, reason: 'unknown_receiver')
        end
      end

      def retain_rta_candidates(candidates, site)
        return candidates & method_lookup(site).targets if site.direct_lookup?

        candidates &= method_lookup(site).targets if virtual_self_scope(site)
        candidates.select { |node| rta_candidate?(node, site) }
      end

      def core_protocol_site(site, protocol)
        if %i[self implicit super].include?(site.receiver_kind)
          caller = nodes.exact(site.caller_id)
          owner = caller&.owner || site.receiver_name
          return unless owner

          singleton = singleton_self?(caller)
          unless uses_protocol?(owner, singleton, site, protocol)
            return if singleton

            tables = other_method_tables(owner, :instance, 'instance_singleton_class')
            return unless tables.any? { |host, kind| uses_protocol?(host, kind == :constant, site, protocol, after: owner) }
          end

          return site.receiver_kind == :super ? site.with(receiver_kind: :implicit) : site
        end

        singleton = site.receiver_kind == :constant
        owners = flow_receiver_types(site, singleton ? :class_object : :instance_types)
        return unless owners || singleton || site.receiver_kind == :instance

        owners ||= [resolved_receiver_owner(site)]
        matches = owners.select { |owner| uses_protocol?(owner, singleton, site, protocol) }
        return if matches.empty?
        return site if matches.size == owners.size

        fact = hash_value(site.metadata, 'receiver_value_fact').merge('values' => matches)
        site.with(receiver_name: matches.first, metadata: site.metadata.merge('receiver_candidates' => matches, 'receiver_value_fact' => fact))
      end

      def core_collection_operation(site)
        if (owner = enumerator_receiver(site))
          return owner if enumerator_method_lookup(site, owner).reason == 'core_enumerator'

          return
        end
        if site.metadata['enumerator_methods']
          if (factory = site.metadata['enumerator_alias'])
            alias_target = method_lookup(site).targets.any? { |target| target.defined_via == :alias_method }
            return 'Kernel' if alias_target && core_protocol_site(site.with(message: factory), 'Kernel')

            return
          end
          return 'Kernel' if method_lookup(site).reason == 'core_protocol' || core_protocol_site(site, 'Kernel') == site

          return
        end
        return unless RubyProtocols::ENUMERABLE_MESSAGES.include?(site.message)

        if (container = RubyProtocols.core_container_owner(site) || inherited_array_zip_receiver(site))
          return if class_info(container) && unproven_constructor_receiver?(site, flow_receiver_types(site, :instance_types))

          entries = instance_lookup_entries(container)
          native = container
          if site.message == 'zip'
            before_enumerable = entries.take_while { |name, _| name != 'Enumerable' }
            if before_enumerable.include?(['Array', '#'])
              entries = before_enumerable
              native = 'Array'
            end
          end
          return if graph.possibly_unavailable?(site, entries) || dynamic_ancestry_uncertain?(site, owners: [container])
          return if entries.any? { |name, separator| collection_definitions("#{name}#{separator}#{site.message}", site).any? }

          return native
        end

        lookup = method_lookup(site)
        'Enumerable' if lookup.reason == 'core_protocol' && core_protocol_site(site, 'Enumerable')
      end

      def fallback_resolution?(site, resolved: nil)
        resolved ||= resolve_call_site(site)
        return false if resolved.empty?

        lookup = method_lookup(site)
        domain = site.test ? :test : :runtime
        fallback = ambiguous_fallback_candidates(site.message, domain: domain)
        !lookup.complete? && resolved.map(&:graph_id).sort == fallback.map(&:graph_id).sort
      end

      private

      def build_other_method_tables(owner, kind, relationship)
        instance_singleton = relationship == 'instance_singleton_class'
        if relationship == 'singleton_method' || (instance_singleton && class_info(owner)&.kind == :class)
          return descendants_of(owner).filter_map { |receiver| [receiver, kind] unless receiver == owner }
        end
        return [] unless class_info(owner)&.kind == :module

        module_receiver_tables(owner).filter_map do |receiver, table_kind|
          if table_kind == :constant
            [receiver, instance_singleton ? :constant : kind]
          elsif instance_singleton
            [receiver, :instance]
          end
        end
      end

      def module_receiver_tables(owner)
        queue = [[owner, :instance]]
        seen = Set.new(queue)
        head = 0
        while head < queue.length
          receiver, kind = queue.fetch(head)
          head += 1
          children = direct_subclasses.fetch(receiver, []).map { |child| [child, kind] }
          children.concat(direct_mixin_tables.fetch(receiver, [])) if kind == :instance
          children.each { |table| queue << table if seen.add?(table) }
        end
        queue.drop(1)
      end

      def direct_mixin_tables
        @direct_mixin_tables ||= Hash.new { |tables, name| tables[name] = [] }.tap do |tables|
          class_infos.each_value do |info|
            (info.includes + info.prepends).uniq.each { |name| tables[name] << [info.id, :instance] }
            (info.singleton_includes + info.singleton_prepends).uniq.each { |name| tables[name] << [info.id, :constant] }
          end
        end
      end

      def direct_subclasses
        @direct_subclasses ||= begin
          subclasses = Hash.new { |hash, key| hash[key] = [] }
          class_infos.each_value do |info|
            subclasses[info.superclass] << info.id if info.superclass
          end
          subclasses.each_value(&:sort!)
          subclasses
        end
      end

      def runtime_nodes_by_name
        @runtime_nodes_by_name ||= method_nodes.reject(&:test).group_by(&:name).freeze
      end

      def definitions_for(symbol_id)
        nodes.definitions_for(symbol_id)
      end

      def canonical_receiver_lookup(site, owner, kind, reason: "cha_#{kind}_lookup", receiver_kind: kind)
        entries = kind == :constant ? singleton_dispatch_entries(owner, site.message) : instance_lookup_entries(owner)
        separator = kind == :constant ? '.' : '#'
        scoped_site = site.with(
          receiver_kind: receiver_kind,
          receiver_name: owner,
          metadata: site.metadata.merge('receiver_candidates' => [owner])
        )
        ordered_method_lookup(
          scoped_site,
          entries,
          reason: reason,
          completeness_entries: [[owner, separator]]
        )
      end

      def flow_instance_method_lookup(site, owners)
        cache_key = [site.call_site_id, owners]
        return @flow_lookup_cache[cache_key] if @flow_lookup_cache.key?(cache_key)

        results = owners.map { |owner| canonical_receiver_lookup(site, owner, :instance, reason: 'flow_instance_lookup') }
        result = results.first if results.one?
        return @flow_lookup_cache[cache_key] = result if result

        @flow_lookup_cache[cache_key] = merge_flow_method_lookups(results)
      end

      def physical_target_id(site)
        hash_value(site.metadata, 'physical_target_definition_id')
      end

      def physical_target_lookup(site)
        target = nodes.exact(physical_target_id(site).to_s)
        return incomplete_method_lookup([], [], 'physical_target_missing') unless target

        MethodLookup.new(
          targets: [target],
          status: :complete,
          lookup_chain: [target.owner],
          reason: 'physical_definition_relation'
        )
      end

      def merge_flow_method_lookups(results, reason: 'flow_instance_lookup')
        targets = results.flat_map(&:targets).uniq(&:graph_id).sort_by(&:graph_id)
        chain = results.flat_map(&:lookup_chain).uniq
        return incomplete_method_lookup(targets, chain, "#{reason}_incomplete") unless results.all?(&:complete?)

        accepted_ids = targets.to_set(&:graph_id)
        rejections = results.flat_map(&:rejected_targets).reject do |rejection|
          accepted_ids.include?(rejection.definition_id)
        end.uniq { |rejection| [rejection.definition_id, rejection.reason] }
        MethodLookup.new(
          targets: targets,
          status: :complete,
          rejected_targets: rejections,
          lookup_chain: chain,
          reason: reason
        )
      end

      def flow_receiver_types(site, kind)
        fact = site.metadata['receiver_value_fact'] || site.metadata[:receiver_value_fact]
        return nil unless fact.is_a?(Hash)
        return nil unless hash_value(fact, 'kind').to_s == kind.to_s
        return nil unless hash_value(fact, 'exact')

        values = Array(hash_value(fact, 'values')).map(&:to_s).reject(&:empty?).uniq.sort
        values unless values.empty?
      end

      def unproven_constructor_receiver?(site, owners)
        return false unless owners

        if site.metadata['derived_via'] == 'rta_implicit'
          proven = ValueFact.allocated_receivers(site.metadata['receiver_value_fact'])
          owners -= proven if proven
        end
        owners.any? { |owner| !constructor_dispatch_exact?(owner, site) }
      end

      def initialize_method_lookup(site)
        return constructor_alias_initialize_lookup(site) if site.metadata['constructor_alias']

        owners = flow_receiver_types(site, :class_object)
        owners ||= relative_class_receivers(nodes.exact(site.caller_id)) if site.metadata['relative_constructor_receiver']
        owners ||= [resolved_receiver_owner(site)]
        results = owners.map { |owner| constructor_initialize_lookup(site, owner) }
        results.one? ? results.first : merge_flow_method_lookups(results, reason: 'flow_initialize_lookup')
      end

      def relative_lifecycle_lookup(site)
        owners = relative_class_receivers(nodes.exact(site.caller_id))
        return incomplete_method_lookup([], [], 'unknown_lifecycle_receiver') if owners.empty?

        results = owners.map { |owner| canonical_receiver_lookup(site, owner, :constant, reason: 'lifecycle_callback') }
        results.one? ? results.first : merge_flow_method_lookups(results, reason: 'relative_lifecycle_lookup')
      end

      def relative_class_receivers(caller)
        return [] unless caller&.method?

        owner = caller.owner
        return class_info(owner) ? descendants_of(owner) : [owner] if caller.kind == :singleton_method
        return [] unless class_info(owner)&.kind == :module

        @singleton_module_hosts[owner] ||= class_infos.values.filter_map do |info|
          info.id if info.kind == :class && singleton_lookup_entries(info.id).include?([owner, '#'])
        end
      end

      def constructor_alias_target_lookup(site)
        owner = resolved_receiver_owner(site)
        entries = constructor_lookup_entries(owner, site)
        return self_method_lookup(site) unless entries

        if builtin_constructor_alias?(site, owner, entries)
          return MethodLookup.new(targets: [], status: :complete, lookup_chain: entries.map(&:first), reason: 'builtin_constructor_alias')
        end

        ordered_method_lookup(site, entries, reason: 'constructor_alias_lookup', completeness_entries: [[owner, '.']]) do |candidate, separator|
          constructor_alias_definitions(site, candidate, separator)
        end
      end

      def constructor_alias_initialize_lookup(site)
        owner = resolved_receiver_owner(site)
        return incomplete_method_lookup([], [], 'constructor_dispatch_unproven') unless class_info(owner)&.kind == :class

        entries = constructor_lookup_entries(owner, site)
        captured = captured_constructor_definitions(site, entries)
        known = entries && !constructor_mutation_blocker?(owner, entries, site)
        results = descendants_of(owner).map do |receiver|
          calls = if known
                    captured.empty? ? [site] : constructor_delegations(site, receiver, captured: captured)
                  end
          constructor_initialize_lookup(site, receiver, calls)
        end
        results.one? ? results.first : merge_flow_method_lookups(results, reason: 'constructor_alias_initialize_lookup')
      end

      def captured_constructor_definitions(site, entries)
        captured_id = site.metadata['captured_constructor_definition_id']
        return [nodes.exact(captured_id)].compact if captured_id

        Array(entries).each do |owner, separator|
          targets = constructor_alias_definitions(site, owner, separator)
          return targets unless targets.empty?
        end
        []
      end

      def builtin_constructor_alias?(site, owner, entries)
        !constructor_mutation_blocker?(owner, entries, site) && captured_constructor_definitions(site, entries).empty?
      end

      def constructor_alias_definitions(site, owner, separator)
        targets = definitions_for("#{owner}#{separator}new")
        own_singleton = owner == site.receiver_name && separator == '.'
        targets.reject { |target| target.file == site.file && (own_singleton || target.line > site.line) }
      end

      def constructor_initialize_lookup(site, owner, calls = constructor_delegations(site, owner))
        return incomplete_method_lookup([], [], 'constructor_dispatch_unproven') unless class_info(owner)&.kind == :class

        unless calls
          initialize_site = site.with(metadata: site.metadata.merge('arguments' => nil))
          lookup = canonical_receiver_lookup(initialize_site, owner, :instance, reason: 'instance_lookup')
          return incomplete_method_lookup(lookup.targets, lookup.lookup_chain, 'constructor_dispatch_unproven')
        end
        return incomplete_method_lookup([], instance_lookup_entries(owner), 'constructor_dispatch_unproven') if calls.empty?

        results = calls.map do |call|
          arguments = hash_value(call.metadata, 'arguments')
          initialize_site = call.equal?(site) ? site : site.with(metadata: site.metadata.merge('arguments' => arguments))
          canonical_receiver_lookup(initialize_site, owner, :instance, reason: 'instance_lookup')
        end
        results.one? ? results.first : merge_flow_method_lookups(results, reason: 'flow_initialize_lookup')
      end

      def initializer_receivers
        @initializer_receivers ||= class_infos.each_value.filter_map do |info|
          next unless info.kind == :class

          owner = dispatched_instance_owner(info.id, 'initialize')
          next unless owner

          targets = definitions_for("#{owner}#initialize").reject(&:test)
          [info.id, targets] unless targets.empty?
        end
      end

      def constructor_delegations(site, owner, captured: nil, explicit_receiver: false)
        entries = constructor_lookup_entries(owner, site)
        return unless entries
        return if constructor_mutation_blocker?(owner, entries, site)

        if captured
          target = captured.first
          entry = [target.owner, target.kind == :singleton_method ? '.' : '#']
          entries = entries.drop_while { |candidate| candidate != entry }
          return if entries.empty?
        end
        calls = [site]
        entries.each do |owner, separator|
          targets = captured || definitions_for("#{owner}#{separator}new")
          captured = nil
          next if targets.empty?
          return [] if owner == 'Class' && separator == '#'

          calls = targets.flat_map do |target|
            next [] if explicit_receiver && calls.first.equal?(site) && private_target_rejected?(site, target)
            next [] if calls.all? { |call| arity_target_rejected?(call, target) }

            constructor_super_calls.fetch(target.graph_id, [])
          end
          break if calls.empty?
        end
        calls
      end

      def constructor_super_calls
        @constructor_super_calls ||= graph.call_sites_for_message('new').select do |site|
          site.receiver_kind == :super
        end.group_by(&:caller_id)
      end

      def constructor_dispatch_exact?(owner, site)
        entries = constructor_lookup_entries(owner, site)
        return false unless entries
        return false if entries.any? { |candidate, separator| constructor_result_definitions(candidate, separator).any? }

        !constructor_mutation_blocker?(owner, entries, site)
      end

      def constructor_result_definitions(owner, separator)
        definitions = definitions_for("#{owner}#{separator}new")
        return definitions if definitions.empty?

        definitions.reject { |definition| method_signatures.dig(definition.graph_id, 'returns_super') }
      end

      def constructor_lookup_entries(owner, site)
        info = class_info(owner)
        return unless info&.kind == :class
        return if dynamic_ancestry_uncertain?(site, owners: [owner])

        entries = singleton_dispatch_entries(owner, 'new')
        entries unless entries.any? do |name, separator|
          next false unless class_info(name)&.dynamic

          separator != '.' || (definitions_for("#{name}#method_missing").empty? && definitions_for("#{name}#respond_to_missing?").empty?)
        end
      end

      def constructor_mutation_blocker?(owner, entries, site)
        graph.possibly_unavailable?(site, entries, message: 'new') ||
          graph.send(:dispatch_blocked?, [owner, *entries.map(&:first)], test: site.test)
      end

      def flow_callable?(site)
        fact = site.metadata['receiver_value_fact'] || site.metadata[:receiver_value_fact]
        fact.is_a?(Hash) && hash_value(fact, 'kind').to_s == 'callable_set' && hash_value(fact, 'exact') == true
      end

      def callable_method_lookup(site)
        fact = site.metadata['receiver_value_fact'] || site.metadata[:receiver_value_fact]
        return incomplete_method_lookup([], [], 'callable_invocation_unknown') unless fact.is_a?(Hash)

        summary = hash_value(fact, 'summary') || {}
        reflection = hash_value(summary, 'reflection_kind')
        return literal_callable_lookup unless reflection

        names = Array(hash_value(fact, 'values')).map(&:to_s).reject(&:empty?).uniq
        return incomplete_method_lookup([], [], 'callable_invocation_dynamic_name') if names.empty?

        caller = nodes.exact(site.caller_id)
        receiver_kind = hash_value(summary, 'receiver_kind').to_s
        owners = Array(hash_value(summary, 'receiver_values')).map(&:to_s)
        owners = [caller&.owner].compact if owners.empty? && receiver_kind != 'unknown'
        if site.metadata['unbound_receiver']
          return fallback_method_lookup(site, reason: 'unknown_receiver') if overridden_unbound_lookup?(site)

          kind = receiver_kind == 'singleton_class' ? :constant : :instance
          return unbound_callable_lookup(site, names, owners, reflection, kind)
        end

        separators = callable_separators(caller, receiver_kind)
        targets = names.flat_map do |name|
          owners.flat_map { |owner| separators.flat_map { |separator| definitions_for("#{owner}#{separator}#{name}") } }
        end.uniq(&:graph_id)
        targets.select! { |target| target.visibility == :public } if reflection == 'public_method'
        return incomplete_method_lookup([], [], 'callable_invocation_missing') if targets.empty?

        MethodLookup.new(
          targets: targets.sort_by(&:graph_id),
          status: targets.length == names.length ? :complete : :partial,
          lookup_chain: targets.map(&:owner).uniq,
          reason: 'callable_invocation'
        )
      end

      def overridden_unbound_lookup?(site)
        return false unless site.metadata['unbound_receiver']

        summary = site.metadata.dig('receiver_value_fact', 'summary')
        return false unless summary.is_a?(Hash)

        reflection = summary['reflection_kind']
        return false if candidate_nodes(reflection).empty? || summary['receiver_kind'] == 'singleton_class'
        return true if %w[unknown instance].include?(summary['receiver_kind'])

        owners = Array(summary['receiver_values'])
        owners = [nodes.exact(site.caller_id)&.owner].compact if owners.empty?
        owners.any? do |owner|
          singleton_lookup_entries(owner).any? { |candidate, separator| definitions_for("#{candidate}#{separator}#{reflection}").any? }
        end
      end

      def unbound_callable_lookup(site, names, owners, reflection, kind)
        return literal_callable_lookup unless owners.any? && %w[bind_call call].include?(site.message)

        lookups = owners.product(names).map do |owner, name|
          reference = site.with(
            message: name, receiver_kind: kind, receiver_name: owner,
            metadata: {
              'symbol_reference' => true, 'original_message' => reflection,
              'unbound_reference' => kind == :constant ? 'singleton_class' : 'instance'
            }
          )
          method_lookup(reference)
        end
        merge_flow_method_lookups(lookups)
      end

      def literal_callable_lookup
        incomplete_method_lookup([], [], 'literal_callable_invocation')
      end

      def callable_separators(caller, receiver_kind)
        return ['.'] if receiver_kind == 'constant'
        return ['#'] if receiver_kind == 'instance'

        [caller&.kind == :singleton_method ? '.' : '#']
      end

      def rta_candidates_for_receiver(site)
        lookup = method_lookup(site)
        return lookup.targets if lookup.complete? || lookup.targets.any? || virtual_self_scope(site)

        candidate_nodes(site.message, domain: site.test ? :test : :runtime)
      end

      def inherited_array_zip_receiver(site)
        return unless site.message == 'zip' && site.receiver_kind == :instance

        owners = flow_receiver_types(site, :instance_types) || [resolved_receiver_owner(site)]
        return unless owners.one?

        owner = owners.first
        owner if cached_lookup_chain(owner).take_while { |name| name != 'Enumerable' }.include?('Array')
      end

      def enumerator_receiver(site)
        source_id = site.metadata['receiver_call_site_id']
        return unless source_id

        cache = (@enumerator_receivers[[site.caller_id, site.test]] ||= {})
        path = []
        owner = loop do
          break cache[source_id] if cache.key?(source_id)

          cache[source_id] = nil
          source = graph.unique_call_site(source_id)
          break unless source && source.caller_id == site.caller_id && RubyProtocols.deferred_enumerator?(source)

          source = source.with(test: true) if site.test && !source.test
          previous_id = source.metadata['receiver_call_site_id']
          unless previous_id
            cache[source_id] = enumerator_type(source, core_collection_operation(source))
            break cache[source_id]
          end

          path << [source_id, source]
          source_id = previous_id
        end
        path.reverse_each do |id, source|
          native_owner = owner && enumerator_method_lookup(source, owner).reason == 'core_enumerator' ? owner : nil
          owner = cache[id] = enumerator_type(source, native_owner)
        end
        owner
      end

      def enumerator_type(source, owner)
        return unless owner
        return 'Enumerator::Chain' if source.message == 'chain'
        return 'Enumerator::Lazy' if source.message == 'lazy' || (owner == 'Enumerator::Lazy' && source.message != 'eager')

        'Enumerator'
      end

      def enumerator_method_lookup(site, owner)
        if owner == 'Enumerator::Chain' && site.metadata['enumerator_factory_reader']
          wrapped = enumerator_method_lookup(site, 'Enumerator')
          return wrapped if wrapped.targets.any? || %w[next next_values peek peek_values feed].include?(site.message)
        end

        entries = cached_lookup_chain(owner)
        undefined = owner == 'Enumerator::Chain' && %w[next next_values peek peek_values feed].include?(site.message)
        if undefined || (owner == 'Enumerator::Chain' && %w[each rewind size inspect].include?(site.message))
          entries = entries.take_while { |name| name != 'Enumerator' }
        end
        entries = entries.map { |name| [name, '#'] }
        scoped = site.with(receiver_kind: :instance, receiver_name: owner, metadata: site.metadata.merge('receiver_candidates' => [owner]))
        changed = graph.possibly_unavailable?(scoped, entries) || dynamic_ancestry_uncertain?(scoped, owners: [owner])
        override = entries.any? { |name, separator| collection_definitions("#{name}#{separator}#{site.message}", site).any? }
        if !changed && !override
          reason = undefined ? 'core_enumerator_undefined' : 'core_enumerator'
          return MethodLookup.new(targets: [], status: :complete, lookup_chain: entries.map(&:first), reason: reason)
        end

        ordered_method_lookup(scoped, entries, reason: 'enumerator_lookup') do |name, separator|
          collection_definitions("#{name}#{separator}#{site.message}", site)
        end
      end

      def collection_definitions(symbol_id, site)
        targets = definitions_for(symbol_id)
        site.test ? targets : targets.reject(&:test)
      end

      def uses_protocol?(owner, singleton, site, protocol, after: nil)
        return false if singleton && protocol == 'Kernel'

        implicit = case protocol
                   when 'BasicObject' then !class_info(owner).nil?
                   when 'Kernel' then cached_lookup_chain(owner).include?('Object')
                   end
        return false unless implicit || singleton || cached_lookup_chain(owner).include?(protocol)

        entries = singleton ? singleton_lookup_entries(owner) : instance_lookup_entries(owner)
        if site.receiver_kind == :super
          index = entries.index([after || owner, singleton && !after ? '.' : '#'])
          return false unless index

          entries = entries.drop(index + 1)
        end
        entries.each do |name, separator|
          return false if definitions_for("#{name}#{separator}#{site.message}").any?
          return true if name == protocol && separator == '#'
        end
        implicit
      end

      def singleton_self?(caller)
        caller&.kind != :instance_method && caller&.defined_via != :dynamic_define_method
      end

      def self_method_lookup(site)
        caller = nodes.exact(site.caller_id)
        owner = caller&.owner || site.receiver_name
        return fallback_method_lookup(site, reason: 'unknown_self_owner') unless owner

        singleton = singleton_self?(caller)
        entries = singleton ? singleton_dispatch_entries(owner, site.message) : instance_lookup_entries(owner)
        separator = singleton ? '.' : '#'
        result = ordered_method_lookup(
          site,
          entries,
          reason: singleton ? 'singleton_self_lookup' : 'instance_self_lookup',
          completeness_entries: [[owner, separator]]
        )
        if site.message == 'new' && !site.metadata['constructor_alias']
          owners = relative_class_receivers(caller)
          owners -= [owner] if singleton
          if owners.any?
            lookups = owners.map do |receiver|
              canonical_receiver_lookup(site, receiver, :constant, reason: 'singleton_self_lookup', receiver_kind: site.receiver_kind)
            end
            return merge_flow_method_lookups([result, *lookups], reason: 'relative_constructor_lookup')
          end
        end
        return incomplete_method_lookup(result.targets, result.lookup_chain, 'virtual_self_lookup') if virtual_self_scope(site)
        return result if !result.unknown? || singleton || site.case_comparison?

        fallback_method_lookup(site, reason: 'self_lookup_fallback')
      end

      def virtual_self_scope(site)
        return unless %i[self implicit].include?(site.receiver_kind)
        return if site.dynamic || site.direct_lookup? || physical_target_id(site)

        caller = nodes.exact(site.caller_id)
        return unless caller&.method? || caller&.defined_via == :dynamic_define_method
        return if site.message == 'new' && relative_class_receivers(caller).any?

        candidates = candidate_nodes(site.message, domain: site.test ? :test : :runtime)
        return if candidates.empty?

        key = [caller.owner, caller.kind, site.message, site.test]
        @virtual_self_scopes.fetch(key) do
          @virtual_self_scopes[key] = build_virtual_self_scope(caller, candidates, site.message)
        end
      end

      def build_virtual_self_scope(caller, candidates, message)
        singleton = caller.kind == :singleton_method
        kind = singleton ? :constant : :instance
        relationship = singleton ? 'singleton_method' : 'instance_singleton_class'
        tables = other_method_tables(caller.owner, kind, relationship)
        return if tables.empty?

        symbols = candidates.to_set(&:symbol_id)
        own_target = first_virtual_target(caller.owner, kind, message, symbols)
        return if own_target && symbols.one?

        alternatives = tables.filter_map do |receiver, table_kind|
          target = first_virtual_target(receiver, table_kind, message, symbols)
          target unless target == own_target
        end
        return if alternatives.empty?

        UnknownScope.new(scope_kind: :symbol, scope_value: alternatives, match: :exact)
      end

      def first_virtual_target(owner, kind, message, symbols)
        entries = kind == :constant ? singleton_dispatch_entries(owner, message) : instance_lookup_entries(owner)
        entries.each do |candidate, separator|
          symbol = "#{candidate}#{separator}#{message}"
          return symbol if symbols.include?(symbol)
        end
        nil
      end

      def super_method_lookup(site)
        caller = nodes.exact(site.caller_id)
        return fallback_method_lookup(site, reason: 'unknown_super_owner') unless caller&.owner

        separator = caller.kind == :singleton_method ? '.' : '#'
        info = class_info(caller.owner)
        return module_super_method_lookup(site, caller, separator) if info&.kind == :module && separator == '#'

        entries = if separator == '.'
                    singleton_dispatch_entries(caller.owner, site.message)
                  else
                    instance_lookup_entries(caller.owner)
                  end
        current_index = entries.index([caller.owner, separator])
        return incomplete_method_lookup([], entries, 'current_implementation_not_in_lookup_chain') unless current_index

        ancestors = entries.drop(current_index + 1)
        result = ordered_method_lookup(
          site,
          ancestors,
          reason: 'super_next_implementation',
          completeness_entries: entries.first(current_index + 1)
        )
        return result unless result.unknown? && ancestors.any? { |owner, _| !class_info(owner) && !CORE_TABLES.include?(owner) }

        fallback_method_lookup(site, reason: 'unknown_super_ancestor')
      end

      def module_super_method_lookup(site, caller, separator)
        hosts = class_infos.values.select { |info| info.kind == :class }.sort_by(&:id).flat_map do |host|
          [instance_lookup_entries(host.id), singleton_lookup_entries(host.id)].filter_map do |entries|
            index = entries.index([caller.owner, separator])
            entries.drop(index + 1) if index
          end
        end
        own_entries = instance_lookup_entries(caller.owner)
        own_index = own_entries.index([caller.owner, separator])
        hosts << own_entries.drop(own_index + 1) if own_index
        results = hosts.map do |entries|
          ordered_method_lookup(site, entries, reason: 'module_super_host_lookup', force_partial: true)
        end
        targets = results.flat_map(&:targets).uniq(&:graph_id).sort_by(&:graph_id)
        chain = results.flat_map(&:lookup_chain).uniq
        incomplete_method_lookup(targets, chain.map { |owner| [owner, '#'] }, 'module_super_open_hosts')
      end

      def lookup_implementations(entries)
        conditional = nil
        entries.each_with_index do |(owner, separator), index|
          targets = yield(owner, separator)
          return [index, targets, conditional] if targets == :core
          next if targets.empty?
          return [index, targets, conditional] unless targets.all? { |target| method_signatures.dig(target.graph_id, 'conditional_definition') }

          (conditional ||= []).concat(targets)
        end
        [nil, [], conditional]
      end

      def ordered_method_lookup(site, entries, reason:, completeness_entries: [], force_partial: false)
        entries = Array(entries)
        unavailable = graph.possibly_unavailable?(site, entries) { private_dispatch_restricted?(site) }
        protocol = RubyProtocols.owner(site.message)
        target_index, targets, conditional = lookup_implementations(entries) do |owner, separator|
          definitions = block_given? ? yield(owner, separator) : definitions_for("#{owner}#{separator}#{site.message}")
          next :core if protocol && owner == protocol && separator == '#' && definitions.empty? && !dynamic_ancestry_uncertain?(site) && !unavailable

          definitions
        end
        if targets == :core
          return MethodLookup.new(targets: [], status: :complete, lookup_chain: entries.map(&:first), reason: 'core_protocol') unless conditional

          targets = []
        end
        if conditional
          unless target_index
            missing = method_missing_lookup(site, entries, reason, completeness_entries, true)
            targets = missing.targets if missing
          end
          targets = conditional | targets
        end
        if unavailable || targets.any? { |target| possibly_inaccessible?(site, target) }
          missing = method_missing_lookup(site, entries, reason, completeness_entries, true, unavailable: true)
          return incomplete_method_lookup(Array(targets) | missing.targets, entries, 'possible_method_missing') if missing
        end

        unless target_index || conditional
          if site.metadata['enumerator_methods'] && !unavailable && !dynamic_ancestry_uncertain?(site) &&
             entries.any? { |owner, separator| separator == '.' || owner == 'Object' || owner == 'Kernel' }
            return MethodLookup.new(targets: [], status: :complete, lookup_chain: entries.map(&:first), reason: 'core_protocol')
          end

          if %w[== != ===].include?(site.message) && !dynamic_ancestry_uncertain?(site) &&
             entries.any? { |owner, separator| separator == '.' || owner == 'Object' || owner == 'Kernel' }
            return MethodLookup.new(targets: [], status: :complete, lookup_chain: entries.map(&:first), reason: 'core_equality')
          end

          missing = method_missing_lookup(site, entries, reason, completeness_entries, force_partial)
          return missing if missing

          targets = dynamic_ancestry_candidates(site, [])
          return incomplete_method_lookup(eligible_targets(site, targets), entries, "#{reason}_missing")
        end

        complete = !force_partial && !conditional && complete_lookup_prefix?(completeness_entries + entries.first(target_index + 1)) &&
                   !dynamic_lookup_chain?(entries) && !dynamic_ancestry_uncertain?(site)
        targets = dynamic_ancestry_candidates(site, targets) if dynamic_ancestry_uncertain?(site)
        return incomplete_method_lookup(eligible_targets(site, targets), entries, "#{reason}_incomplete") unless complete

        if targets.any? { |target| protected_visibility_outcome(site, target) == :unknown }
          return incomplete_method_lookup(targets, entries, "#{reason}_protected_context_unknown")
        end

        accepted, target_rejections = apply_complete_target_constraints(site, targets)
        shadowed = shadowed_rejections(site.message, entries.drop(target_index + 1))
        MethodLookup.new(
          targets: accepted,
          status: :complete,
          rejected_targets: target_rejections + shadowed,
          lookup_chain: entries.map(&:first),
          reason: reason
        )
      end

      def method_missing_lookup(site, entries, reason, completeness_entries, force_partial, unavailable: false)
        return if site.unbound_reference? || (site.synthetic_initialize? && !unavailable)

        missing_index, targets, conditional = lookup_implementations(entries) do |owner, separator|
          definitions_for("#{owner}#{separator}method_missing")
        end
        return unless missing_index || conditional
        return if !unavailable && site.message == 'new' && entries.any? { |name, sep| sep == '.' && class_info(name)&.kind == :class }

        return incomplete_method_lookup(conditional | targets, entries, "#{reason}_method_missing_incomplete") if conditional

        prefix = completeness_entries + entries.first(missing_index + 1)
        complete = !force_partial && complete_lookup_prefix?(prefix) && !dynamic_lookup_chain?(entries) &&
                   !dynamic_ancestry_uncertain?(site)
        return incomplete_method_lookup(targets, entries, "#{reason}_method_missing_incomplete") unless complete

        MethodLookup.new(
          targets: targets,
          status: :complete,
          lookup_chain: entries.map(&:first),
          reason: "#{reason}_method_missing"
        )
      end

      def incomplete_method_lookup(targets, entries, reason)
        targets = Array(targets)
        MethodLookup.new(
          targets: targets,
          status: targets.empty? ? :unknown : :partial,
          lookup_chain: Array(entries).map { |entry| entry.is_a?(Array) ? entry.first : entry },
          reason: reason
        )
      end

      def fallback_method_lookup(site, reason:)
        domain = site.test ? :test : :runtime
        targets = ambiguous_fallback_candidates(site.message, domain: domain)
        incomplete_method_lookup(eligible_targets(site, targets), [], reason)
      end

      def eligible_targets(site, targets)
        targets = targets.select { |target| target.kind == :instance_method } if site.metadata['unbound_reference'] == 'instance'
        targets = targets.reject { |target| singleton_on_instance?(site, target) } if targets.any? && %i[self implicit].include?(site.receiver_kind)
        site.public_only_reference? ? targets.select { |target| target.visibility == :public } : targets
      end

      def singleton_on_instance?(site, target)
        return false unless target.kind == :singleton_method && site.receiver_name == target.owner
        return false unless %i[self implicit].include?(site.receiver_kind)
        return false if CORE_TABLES.include?(target.owner)

        caller = nodes.exact(site.caller_id)
        caller&.kind == :instance_method && caller.owner == target.owner && class_info(target.owner)&.kind == :class
      end

      def apply_complete_target_constraints(site, targets)
        accepted = []
        rejected = []
        targets.each do |target|
          visibility_reason = visibility_rejection_reason(site, target)
          if visibility_reason
            rejected << RejectedTarget.new(definition_id: target.graph_id, reason: visibility_reason)
          elsif arity_target_rejected?(site, target)
            rejected << RejectedTarget.new(definition_id: target.graph_id, reason: 'arity_mismatch')
          else
            accepted << target
          end
        end
        [accepted, rejected]
      end

      def possibly_inaccessible?(site, target)
        case target.visibility
        when :private then private_dispatch_restricted?(site)
        when :protected then protected_visibility_outcome(site, target) != :allow
        end
      end

      def visibility_rejection_reason(site, target)
        return 'protected_visibility' if protected_visibility_outcome(site, target) == :reject

        'private_visibility' if private_target_rejected?(site, target)
      end

      def protected_visibility_outcome(site, target)
        return :allow unless target.visibility == :protected
        return :allow if site.synthetic_initialize? || site.metadata['implicit_private_dispatch'] == true

        original = site.metadata['original_message'] || site.metadata[:original_message]
        return :reject if original.to_s == 'public_send' || site.public_only_reference?
        return :allow if site.unbound_reference?
        return :allow if original.to_s == 'respond_to?' && site.metadata['include_private']
        return :allow if %w[send __send__ method].include?(original.to_s)
        return :allow if %i[implicit self super].include?(site.receiver_kind)

        caller_owner = nodes.exact(site.caller_id)&.owner
        receiver_owner = resolved_receiver_owner(site)
        return :unknown unless protected_context_known?(caller_owner, receiver_owner, target.owner)

        caller_family = cached_lookup_chain(caller_owner).include?(target.owner)
        receiver_family = cached_lookup_chain(receiver_owner).include?(target.owner)
        caller_family && receiver_family ? :allow : :reject
      end

      def protected_context_known?(*owners)
        owners.all? do |owner|
          info = class_info(owner)
          info && !info.dynamic
        end
      end

      def private_target_rejected?(site, target)
        target.visibility == :private && private_dispatch_restricted?(site)
      end

      def private_dispatch_restricted?(site)
        return true if site.public_only_reference?
        return false if site.unbound_reference?
        return false if site.metadata['implicit_private_dispatch'] == true
        return true if site.metadata['original_message'] == 'public_send'
        return false if %i[implicit self super].include?(site.receiver_kind)

        original = site.metadata['original_message'] || site.metadata[:original_message]
        return false if %w[send __send__ method].include?(original.to_s)

        if original.to_s == 'respond_to?'
          include_private = if site.metadata.key?('include_private')
                              site.metadata['include_private']
                            else
                              site.metadata[:include_private]
                            end
          return include_private == false
        end

        true
      end

      def arity_target_rejected?(site, target)
        arguments = site.metadata['arguments'] || site.metadata[:arguments]
        signature = method_signatures[target.graph_id]
        return false unless arguments.is_a?(Hash) && signature.is_a?(Hash)
        return false unless hash_value(arguments, 'complete') && hash_value(signature, 'complete')

        keywords = Array(hash_value(arguments, 'keywords')).map(&:to_s)
        required = Array(hash_value(signature, 'required_keywords')).map(&:to_s)
        accepted = Array(hash_value(signature, 'accepted_keywords')).map(&:to_s)
        keyword_rest = hash_value(signature, 'keyword_rest')
        accepts_keywords = hash_value(signature, 'accepts_keywords')
        accepts_keywords = required.any? || accepted.any? || keyword_rest if accepts_keywords.nil?
        no_keywords = hash_value(signature, 'no_keywords')

        count = hash_value(arguments, 'positional_count').to_i
        if keywords.any? && !accepts_keywords
          return true if no_keywords

          count += 1
        end

        minimum = hash_value(signature, 'minimum_positionals').to_i
        maximum = hash_value(signature, 'maximum_positionals')
        return true if count < minimum || (!maximum.nil? && count > maximum.to_i)
        return false unless accepts_keywords
        return true unless (required - keywords).empty?

        !keyword_rest && !(keywords - accepted).empty?
      end

      def hash_value(hash, key)
        hash.key?(key) ? hash[key] : hash[key.to_sym]
      end

      def shadowed_rejections(message, entries)
        entries.flat_map do |owner, separator|
          definitions_for("#{owner}#{separator}#{message}").map do |target|
            RejectedTarget.new(definition_id: target.graph_id, reason: 'shadowed_by_lookup_order')
          end
        end
      end

      def complete_lookup_prefix?(entries)
        entries.all? do |owner, _separator|
          info = class_info(owner)
          info && !info.dynamic
        end
      end

      def dynamic_lookup_chain?(entries)
        entries.any? { |owner, _separator| class_info(owner)&.dynamic }
      end

      def dynamic_ancestry_uncertain?(site, owners: receiver_candidates(site))
        owners = [nodes.exact(site.caller_id)&.owner].compact if owners.empty?
        graph.send(:dispatch_blocked?, owners, test: site.test, kinds: [:dynamic_ancestry])
      end

      def dynamic_ancestry_candidates(site, targets)
        return targets unless dynamic_ancestry_uncertain?(site)

        domain = site.test ? :test : :runtime
        (Array(targets) + ambiguous_fallback_candidates(site.message, domain: domain)).uniq(&:graph_id).sort_by(&:graph_id)
      end

      def resolved_receiver_owner(site)
        candidates = receiver_candidates(site)
        candidates.find { |owner| class_info(owner) } || candidates.first
      end

      def instance_lookup_entries(owner)
        cached_lookup_chain(owner).map { |candidate| [candidate, '#'] }
      end

      def singleton_dispatch_entries(owner, message)
        entries = singleton_lookup_entries(owner)
        return entries unless message == 'new' && !class_info('Class') && class_info(owner)&.kind == :class && definitions_for('Class#new').any?

        [*entries, ['Class', '#']]
      end

      def singleton_lookup_entries(owner, seen = Set.new)
        top_level = seen.empty?
        return @singleton_lookup_chain_cache[owner] if top_level && @singleton_lookup_chain_cache.key?(owner)
        return [] unless owner && seen.add?(owner)

        info = class_info(owner)
        result = if info
                   prepends = info.singleton_prepends.reverse.flat_map do |extension|
                     method_lookup_chain(extension).map { |candidate| [candidate, '#'] }
                   end
                   extensions = info.singleton_includes.reverse.flat_map do |extension|
                     method_lookup_chain(extension).map { |candidate| [candidate, '#'] }
                   end
                   [*prepends, [owner, '.'], *extensions, *singleton_lookup_entries(info.superclass, seen)]
                 elsif (parent = implicit_core_parent(owner))
                   [[owner, '.'], *singleton_lookup_entries(parent, seen)]
                 else
                   [[owner, '.']]
                 end
        return result unless top_level

        result.concat(core_instance_tables(info.kind)) if info
        @singleton_lookup_chain_cache[owner] = result.freeze
      end

      def core_instance_tables(kind)
        @core_tables[kind] ||= cached_lookup_chain(kind == :class ? 'Class' : 'Module').filter_map do |owner|
          [owner, '#'] if class_info(owner)
        end
      end

      def receiver_candidates(site)
        candidates = site.metadata['receiver_candidates'] || site.metadata[:receiver_candidates]
        Array(candidates).compact.empty? ? [site.receiver_name].compact : Array(candidates).compact
      end

      def rta_candidate?(node, site)
        return false if node.visibility != :public && site.public_only_reference?
        return false if singleton_on_instance?(site, node)
        return true unless node.kind == :instance_method
        return true if node.name == 'method_missing' && site.message != node.name
        return true if site.metadata['receiver_call_site_id'] && enumerator_receiver(site)

        caller = nodes[site.caller_id]
        caller_owner = caller&.owner
        return true if site.receiver_kind == :super
        if node.symbol_id == 'Class#new' && %i[constant self implicit].include?(site.receiver_kind)
          return receiver_candidates(site).any? { |owner| class_info(owner)&.kind == :class }
        end

        if site.receiver_kind == :constant || (%i[self implicit].include?(site.receiver_kind) && singleton_self?(caller))
          return method_lookup(site).targets.include?(node)
        end
        return dispatched_instance_owner(caller_owner, site.message) == node.owner if %i[self implicit].include?(site.receiver_kind)

        return true if node.owner == caller_owner
        return true if class_info(node.owner)&.dynamic

        rta_instantiated_owners(site.message).include?(node.owner)
      end

      # RTA evaluates every candidate for a call site against the same set of
      # scanned allocations. Cache dispatched owners once per message so the
      # candidate path stays linear in the number of candidates.
      def rta_instantiated_owners(message)
        @rta_instantiated_owner_cache.fetch(message) do
          @rta_instantiated_owner_cache[message] = instantiated_classes.each_with_object(Set.new) do |owner, owners|
            dispatched = dispatched_instance_owner(owner, message)
            owners << dispatched if dispatched
          end
        end
      end

      def dispatched_instance_owner(owner, message)
        key = [owner, message]
        if @dispatch_cache.key?(key)
          @resolution_cache_hits += 1
          return @dispatch_cache[key]
        end

        @resolution_cache_misses += 1
        @dispatch_cache[key] = cached_lookup_chain(owner).find do |candidate|
          definitions_for("#{candidate}##{message}").any?
        end
      end

      def cached_lookup_chain(owner)
        @lookup_chain_cache[owner] ||= method_lookup_chain(owner)
      end

      def method_lookup_chain(owner, seen = Set.new)
        return [] unless owner && seen.add?(owner)

        info = class_info(owner)
        return [owner] unless info || CORE_PARENTS.key?(owner)

        prepends = info ? info.prepends.reverse.flat_map { |name| method_lookup_chain(name, seen) } : []
        includes = info ? info.includes.reverse.flat_map { |name| method_lookup_chain(name, seen) } : []
        if %w[Array Hash Range Enumerator].include?(owner) && (owner == 'Enumerator' || class_info('Enumerable'))
          includes.concat(method_lookup_chain('Enumerable', seen))
        end
        includes.concat(method_lookup_chain('Kernel', seen)) if owner == 'Object' && class_info('Kernel')
        parent = info&.superclass || implicit_core_parent(owner)
        prepends + [owner] + includes + method_lookup_chain(parent, seen)
      end

      def implicit_core_parent(owner)
        return if owner == 'Object' && !class_info('BasicObject')

        CORE_PARENTS[owner]
      end

      def ancestor_chain(owner)
        chain = []
        current = class_info(owner)&.superclass
        while current && !chain.include?(current)
          chain << current
          current = class_info(current)&.superclass
        end
        chain
      end
    end
  end
end
