# frozen_string_literal: true

module Necropsy
  module Analysis
    class UncertainCallers
      def initialize(graph:, reachability:)
        @graph = graph
        @reachability = reachability
      end

      def call
        origins = propagate_uncertainty
        protect_module_function_sources
        graph.remove_uninvoked_implicit_calls do |blocker|
          caller_id = dispatch_caller(blocker)
          producer = graph.nodes.exact(caller_id)
          next false unless producer&.method? && graph.analyze_source?(producer.file)
          next false if reachable?(caller_id) || reachability.test_paths.key?(caller_id) || origins.key?(caller_id)
          next false if graph.dynamic_alive?(caller_id) || graph.matching_blockers(producer).any?

          graph.methods_in_blocker_scope(blocker).none? { |target| origins.key?(target.graph_id) }
        end
      end

      private

      attr_reader :graph, :reachability

      def protect_module_function_sources
        graph.method_nodes.each do |copy|
          next unless copy.defined_via == :module_function

          graph.definitions_for("#{copy.owner}##{copy.name}").each do |source|
            next unless source.file == copy.file && source.line == copy.line && source.end_line == copy.end_line

            required, candidates = [copy, source].partition do |node|
              reachable?(node.graph_id) || reachability.test_paths.key?(node.graph_id) ||
                graph.dynamic_alive?(node.graph_id) || graph.matching_blockers(node).any?
            end
            next unless required.one?

            graph.add_blocker(Blocker.new(
                                kind: :declaration_dependency, scope_kind: :definition, scope_value: candidates.first.graph_id,
                                source: :reachability, suggested_action: :review_method_activation,
                                reason: "The same module_function definition also defines #{required.first.symbol_id}",
                                metadata: { 'file' => copy.file, 'line' => copy.line, 'related_definition_id' => required.first.graph_id }
                              ))
          end
        end
      end

      def propagate_uncertainty
        blockers = graph.blockers
        references = blockers.select { |blocker| blocker.kind == :unparsed_external_reference && blocker.caller_domain == :runtime }
        bodies = blockers.select { |blocker| blocker.metadata['synthetic_body_definition_id'] && blocker.caller_domain == :runtime }
                         .group_by { |blocker| dispatch_caller(blocker) }
        dispatches = blockers.select { |blocker| unresolved_invocation?(blocker) }.group_by { |blocker| dispatch_caller(blocker) }
        constructors = graph.call_sites_for_message('new').select { |site| unknown_constructor_call?(site) }.group_by(&:caller_id)
        unrooted_loads = graph.observation.dig('unrooted_load_units', 'count') != 0
        return {} unless unrooted_loads || references.any? || bodies.any? || dispatches.each_key.any? { |id| reachable?(id) } ||
                         constructors.each_key.any? { |id| reachable?(id) }

        production = Reachability::Engine.new(graph).production_paths { |evidence| invocation_edge?(evidence) }
        seeds = dispatches.filter_map { |caller_id, blockers| blockers if production.key?(caller_id) }.flatten(1)
        queue = []
        origins = {}
        pending = {}
        constructor_shapes = Set.new
        enqueue_target = lambda do |node, metadata, target = node|
          callee_id = node.graph_id
          next if node.test || origins.key?(callee_id) || production.key?(callee_id)

          origins[callee_id] = [target, metadata]
          queue << callee_id
        end
        activate_targets(seeds, pending, &enqueue_target)
        references.each do |reference|
          target = graph.nodes.exact(reference.scope_value)
          enqueue_target.call(target, reference.metadata) if target
        end
        bodies.each do |caller_id, definitions|
          next unless production.key?(caller_id) || (production.empty? && file_unit?(graph.nodes.exact(caller_id)))

          activate_bodies(definitions, pending, &enqueue_target)
        end
        constructors.each do |caller_id, sites|
          activate_initializers(sites, constructor_shapes, &enqueue_target) if production.key?(caller_id)
        end

        activate_load_units(production, &enqueue_target) if unrooted_loads || bodies.any?

        head = 0
        while head < queue.length
          caller_id = queue.fetch(head)
          head += 1
          activate_targets(dispatches[caller_id], pending, &enqueue_target) if dispatches.key?(caller_id)
          activate_bodies(bodies[caller_id], pending, &enqueue_target) if bodies.key?(caller_id)
          activate_initializers(constructors[caller_id], constructor_shapes, &enqueue_target) if constructors.key?(caller_id)

          origin = origins.fetch(caller_id)
          graph.edges_from(caller_id, domain: :runtime).each do |callee_id, evidence|
            next if origins.key?(callee_id) || production.key?(callee_id)
            next if graph.nodes.exact(callee_id).test || !invocation_edge?(evidence)

            origins[callee_id] = origin
            queue << callee_id
            add_blocker(callee_id, caller_id, *origin) unless reachable?(callee_id)
          end
        end
        origins
      end

      def activate_bodies(definitions, pending, &)
        activate_targets(definitions.select { |blocker| blocker.metadata['forwards_super'] }, pending, &)
        definitions.each do |blocker|
          body = graph.nodes.exact(blocker.metadata['synthetic_body_definition_id'])
          yield body, blocker.metadata if body
        end
      end

      def activate_load_units(production, &enqueue_target)
        return activate_rootless_units(&enqueue_target) if production.empty?

        visited_files = Set.new
        production.each_key do |definition_id|
          definition = graph.nodes.exact(definition_id)
          next if definition.file_root?
          next unless visited_files.add?(definition.file)

          unit = graph.nodes["file:#{definition.file}"]
          next unless file_unit?(unit) && !reachable?(unit.graph_id)

          enqueue_target.call(unit, load_origin(unit, definition), definition)
        end
      end

      def activate_rootless_units
        visited = Set.new
        graph.call_sites.each do |site|
          next if site.test || presence_reference?(site.metadata)

          unit = graph.nodes.exact(site.caller_id)
          next unless file_unit?(unit) && visited.add?(unit.graph_id)

          yield unit, load_origin(unit, unit)
        end
      end

      def file_unit?(node)
        node&.file_root? && !node.test
      end

      def load_origin(unit, target)
        { 'file' => unit.file, 'line' => target.line, 'load_unit_definition_id' => unit.graph_id }
      end

      def activate_targets(blockers, pending)
        with_site, without_site = blockers.partition { |blocker| blocker.metadata.key?('call_site_id') }
        (with_site + without_site).each do |blocker|
          key = graph.blocker_scope_key(blocker)
          candidates = pending[key] ||= graph.methods_in_blocker_scope(blocker)
          next if candidates.empty?

          metadata = blocker.metadata
          known = Array(metadata['known_target_definition_ids'] || metadata[:known_target_definition_ids]).to_set(&:to_s)
          # Later dispatches sharing this scope only need to check the known targets skipped so far.
          pending[key] = candidates.select do |node|
            next true if known.include?(node.graph_id)

            yield node, blocker.metadata
            false
          end
        end
      end

      def activate_initializers(sites, shapes)
        sites.each do |site|
          arguments = site.metadata['arguments']
          shape = arguments if arguments.is_a?(Hash) && (arguments['complete'] || arguments[:complete])
          next unless shapes.add?(shape)

          metadata = site.to_h.slice('caller_id', 'call_site_id', 'file', 'line')
          graph.uncertain_constructor_initializers(site).each do |target|
            add_blocker(target.graph_id, site.caller_id, target, metadata) unless reachable?(target.graph_id)
            yield target, metadata
          end
        end
      end

      def unknown_constructor_call?(site)
        return false if site.test || site.dynamic || site.receiver_kind != :unknown || site.receiver_name

        metadata = site.metadata
        metadata['original_message'] == 'new' && !metadata['symbol_reference'] &&
          Array(metadata['receiver_candidates']).empty? && !metadata.dig('receiver_value_fact', 'exact')
      end

      def unresolved_invocation?(blocker)
        return false unless blocker.caller_domain == :runtime
        return false unless %i[dynamic_dispatch dynamic_unbound_method partial_dispatch unknown_dispatch].include?(blocker.kind)

        metadata = blocker.metadata
        original_message = metadata['original_message'] || metadata[:original_message]
        return true unless original_message == 'respond_to?'

        blocker.message == 'respond_to?' && !metadata.key?('include_private') && !metadata.key?(:include_private)
      end

      def dispatch_caller(blocker)
        blocker.metadata['caller_id'] || blocker.metadata[:caller_id]
      end

      def reachable?(definition_id)
        reachability.runtime_paths.key?(definition_id) || reachability.external_paths.key?(definition_id)
      end

      def invocation_edge?(evidence)
        evidence.any? { |record| record.grade != :observed && !presence_reference?(record.metadata['metadata']) }
      end

      def presence_reference?(metadata)
        metadata.is_a?(Hash) && metadata['symbol_reference'] && metadata['original_message'] == 'respond_to?'
      end

      def add_blocker(callee_id, caller_id, target, metadata)
        return if graph.dynamic_alive?(callee_id) || graph.matching_blockers(callee_id).any?

        load_unit_id = metadata['load_unit_definition_id']
        reason = if load_unit_id && target.method?
                   "May be called when #{target.file} is loaded to define #{target.symbol_id}"
                 elsif load_unit_id
                   "May be called when #{target.file} is loaded"
                 elsif metadata['match_kind']
                   "May be called through #{target.symbol_id}, referenced by #{metadata['file']}:#{metadata['line']}"
                 elsif metadata['synthetic_body_definition_id']
                   "May be called by a dynamic block or method at #{target.file}:#{target.line}"
                 elsif callee_id == target.graph_id
                   'Class#new may invoke this initializer through an unresolved receiver'
                 else
                   "May be called through #{target.symbol_id}, a possible target of unresolved dispatch"
                 end
        graph.add_blocker(Blocker.new(
                            kind: :uncertain_caller,
                            scope_kind: :definition,
                            scope_value: callee_id,
                            source: :reachability,
                            reason: reason,
                            suggested_action: load_unit_id ? :review_load_paths : :review_receiver_flow,
                            metadata: metadata.slice('caller_id', 'call_site_id', 'file', 'line', 'load_unit_definition_id').merge(
                              'target_definition_id' => target.graph_id, 'via_definition_id' => caller_id
                            )
                          ))
      end
    end
  end
end
