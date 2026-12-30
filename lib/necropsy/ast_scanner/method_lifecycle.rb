# frozen_string_literal: true

module Necropsy
  class AstScanner
    METHOD_LIFECYCLE_HOOKS = {
      add: 'method_added', remove_method: 'method_removed', undef_method: 'method_undefined'
    }.freeze
    METHOD_LIFECYCLE_NAMES = METHOD_LIFECYCLE_HOOKS.values.flat_map { |name| [name, "singleton_#{name}"] }.to_set.freeze
    MethodLifecycleEvent = Data.define(:operation, :owner, :kind, :name, :order, :eager, :definite, :location, :definition_id, :origin, :relative)
    MethodLifecycleIndex = Data.define(:hooks, :eager, :tables, :owners, :core, :optional, :kind)
    private_constant :METHOD_LIFECYCLE_HOOKS, :METHOD_LIFECYCLE_NAMES, :MethodLifecycleEvent, :MethodLifecycleIndex

    private

    def record_method_lifecycle_event(context, source, operation, owner, kind, name, definition = nil)
      if definition && context.static_ancestry && context.current_caller_id == context.root_id
        @method_lifecycle_events << definition
        return
      end

      relative = context.current_kind == :singleton_method && owner == context.owner && source.is_a?(Prism::CallNode) &&
                 (!source.receiver || source.receiver.is_a?(Prism::SelfNode))
      @method_lifecycle_events << MethodLifecycleEvent.new(
        operation: operation, owner: owner, kind: kind, name: name, order: @method_lifecycle_events.length,
        eager: context.current_caller_id == context.root_id, definite: context.static_ancestry, location: lifecycle_location(source, context),
        definition_id: definition&.graph_id, origin: definition&.defined_via || operation, relative: relative
      )
    end

    def record_method_lifecycle_relation(group, context)
      @method_lifecycle_relations[group] = [context.relative_file, @method_lifecycle_events.length]
    end

    def record_object_singleton_callback(node, context, owner, receiver_kind)
      if owner && receiver_kind == :instance && (!node.receiver || node.receiver.is_a?(Prism::SelfNode))
        return record_method_lifecycle_event(context, node, :add, owner, :relative_object, nil)
      end

      fact = context.flow_result&.fact_for(node.receiver)
      if fact&.exact_class_object? || fact&.exact_instance_types?
        owners = fact.values
        receiver_kind = fact.exact_class_object? ? :constant : :instance
      elsif owner && %i[constant instance].include?(receiver_kind)
        owners = [owner]
      else
        return
      end
      kind = receiver_kind == :constant ? :singleton_method : :object_method
      owners.each do |name|
        record_method_lifecycle_event(context, node, :add, name, kind, nil)
      end
    end

    def record_method_lifecycle_callbacks
      return unless @method_lifecycle_events.any? { |event| METHOD_LIFECYCLE_NAMES.include?(event.name) }

      roots = nodes.select(&:file_root?).to_h { |node| [node.file, node.graph_id] }
      @method_lifecycle_events.map!.with_index do |event, order|
        next event unless event.is_a?(Node)

        location = { caller_id: roots.fetch(event.file), file: event.file, test: event.test, line: event.line, structural_digest: event.body_digest }
        MethodLifecycleEvent.new(
          operation: :add, owner: event.owner, kind: event.kind, name: event.name, order: order,
          eager: true, definite: true, location: location, definition_id: event.graph_id, origin: event.defined_via, relative: false
        )
      end
      changes = @method_lifecycle_events.select { |event| METHOD_LIFECYCLE_NAMES.include?(event.name) }
      hooks = changes.group_by { |event| [event.owner, event.kind, event.name] }
      eager = changes.select(&:eager).group_by { |event| [event.owner, event.kind, event.name, event.location.fetch(:file)] }
      tables = Hash.new { |cache, key| cache[key] = method_lifecycle_tables(*key) }
      messages = changes.to_set(&:name)
      index = MethodLifecycleIndex.new(hooks, eager, tables, {}, {}, {}, :singleton_method)
      instances = nil
      @method_lifecycle_events.each do |event|
        message = METHOD_LIFECYCLE_HOOKS.fetch(event.operation)
        message = "singleton_#{message}" unless event.kind == :instance_method
        next unless messages.include?(message)

        if event.relative || event.kind == :relative_object
          receiver = event.relative ? :self : event.owner
          emit_lifecycle_callback(event.origin, receiver, event.location, message, receiver_kind: :self)
          next
        end

        object = event.kind == :object_method
        instances ||= index.with(kind: :instance_method, owners: {}, core: {}) if object
        method_lifecycle_targets(event, message, object ? instances : index).each do |id|
          emit_lifecycle_callback(event.origin, event.owner, event.location, message,
                                  definition_id: id, receiver_kind: object ? :instance : :constant)
        end
      end
    end

    def method_lifecycle_targets(event, message, index)
      test = event.location.fetch(:test)
      receiver = next_method_lifecycle_owner(event.owner, message, test, index)
      mod = class_data.dig(event.owner, :kind) == :module
      core = index.core[[mod, test, message]] ||= core_lifecycle_tables(mod, test, message, index)
      return [] unless receiver || core.any?

      targets = Set.new
      file = event.location.fetch(:file)
      each_method_lifecycle_table(receiver, message, test, index, core) do |owner, kind, relations|
        next if event.eager && relations&.any? { |relation_file, order| relation_file == file && order > event.order }

        key = [owner, kind, message]
        declarations = index.hooks[key]
        next unless declarations

        local_key = [*key, file]
        local = index.eager[local_key] if event.eager
        # A require or deferred call can replace the local hook between two declarations.
        if local&.size != declarations.size
          optional = index.optional[[local_key, test, event.eager]] ||= declarations.filter_map do |definition|
            definition.definition_id if (test || !definition.location.fetch(:test)) &&
                                        (!event.eager || !definition.eager || definition.location.fetch(:file) != file)
          end
          targets.merge(optional)
        end
        next unless local

        active = active_method_lifecycle_hook(local, event.order, targets)
        next if !active || active == :remove_method || relations&.any? { |source, _| source != file }

        return targets
      end
      targets
    end

    def active_method_lifecycle_hook(changes, order, targets)
      # Ruby invokes the hook after mutating the table, even when the change defines the hook itself.
      index = changes.bsearch_index { |change| change.order > order } || changes.length
      while index.positive?
        index -= 1
        change = changes.fetch(index)
        targets.add(change.definition_id) if change.operation == :add
        return change.operation if change.definite
      end
      nil
    end

    def core_lifecycle_tables(mod, test, message, index)
      core = if index.kind == :instance_method
               %w[Object Kernel BasicObject]
             elsif mod
               %w[Module Object Kernel BasicObject]
             else
               %w[Class Module Object Kernel BasicObject]
             end
      core.flat_map { |name| index.tables[[name, test, :instance_method]] }
          .select { |name, kind| index.hooks.key?([name, kind, message]) }
    end

    def each_method_lifecycle_table(owner, message, test, index, core, &)
      seen = Set.new
      while owner && seen.add?(owner)
        index.tables[[owner, test, index.kind]].each(&)
        parent = resolve_candidate_group(Array(class_data.dig(owner, :superclass_candidates)))
        owner = next_method_lifecycle_owner(parent, message, test, index)
      end
      core.each(&)
    end

    def next_method_lifecycle_owner(owner, message, test, index)
      cache = index.owners
      key = [owner, message, test]
      return cache[key] if cache.key?(key)

      visited = Set.new
      while owner && !cache.key?([owner, message, test]) && visited.add?(owner)
        if index.tables[[owner, test, index.kind]].any? { |name, kind| index.hooks.key?([name, kind, message]) }
          cache[[owner, message, test]] = owner
          break
        end

        owner = resolve_candidate_group(Array(class_data.dig(owner, :superclass_candidates)))
      end
      target = cache[[owner, message, test]]
      visited.each { |name| cache[[name, message, test]] = target }
      target
    end

    def method_lifecycle_tables(owner, test, kind)
      singleton = kind == :singleton_method
      [
        *method_lifecycle_mixins(owner, singleton ? :singleton_prepends : :prepends, test, [], Set.new),
        [owner, kind],
        *method_lifecycle_mixins(owner, singleton ? :singleton_includes : :includes, test, [], Set.new)
      ]
    end

    def method_lifecycle_mixins(owner, relation, test, locations, seen)
      data = class_data[owner]
      return [] unless data

      mixins = {}
      convention_relation_groups(data, [relation], production: !test).each do |group|
        mixins[resolve_candidate_group(group)] ||= @method_lifecycle_relations.fetch(group)
      end
      mixins.to_a.reverse.flat_map do |mixin, location|
        next [] unless seen.add?(mixin)

        active = locations + [location]
        [
          *method_lifecycle_mixins(mixin, :prepends, test, active, seen),
          [mixin, :instance_method, active],
          *method_lifecycle_mixins(mixin, :includes, test, active, seen)
        ]
      end
    end
  end
end
