# frozen_string_literal: true

module Necropsy
  module BlockerMatching
    VISIBILITY_INDEPENDENT_BLOCKERS = %i[
      analyzer_failure duplicate_definition parse_incomplete rails_route_health reference_scan_incomplete
      reference_scope_incomplete source_discovery_incomplete uncertain_caller unparsed_external_reference
      dynamic_singleton_definition unsound_rta_pruning
    ].freeze
    private_constant :VISIBILITY_INDEPENDENT_BLOCKERS

    DISPATCH_BLOCKER_KINDS = %i[dynamic_ancestry unsupported_refinement variable_eval].freeze
    private_constant :DISPATCH_BLOCKER_KINDS

    def blockers
      @blockers.dup
    end

    def possibly_unavailable?(site, entries, message: site.message)
      changes = @method_changes[message]
      return false unless changes
      return true if changed_method_table?(changes[:removed], entries, site.test)

      changed_method_table?(changes[:visibility], entries, site.test) && (!block_given? || yield)
    end

    def add_blocker(blocker)
      blocker, key = canonical_blocker(blocker)
      return blocker unless @blocker_keys.add?(key)

      reset_dispatch if blocker.kind == :dynamic_ancestry || method_change?(blocker)
      @blockers << blocker
      @blocker_keys_by_object[blocker] = key
      index_blocker(blocker)
      blocker
    end

    # Test-source uncertainty is diagnostic-only for production findings. A test
    # call site cannot make a production definition callable in the deployed app.
    def matching_blockers(node_or_id, caller_domain: :runtime)
      node = node_or_id.is_a?(Node) ? node_or_id : nodes[node_or_id]
      return [] unless node

      blocker_candidates(node).select do |blocker|
        blocker.caller_domain == caller_domain.to_sym && blocker_matches_node?(blocker, node)
      end
    end

    # Sites with the same target scope can exclude different known definitions.
    def blocker_scope_key(blocker)
      metadata = blocker.metadata
      [
        blocker.kind, blocker.scope_kind, blocker.scope_value, blocker_scope_match(blocker), blocker.message,
        metadata['receiver_kind'] || metadata[:receiver_kind], metadata['caller_kind'] || metadata[:caller_kind],
        metadata['original_message'] || metadata[:original_message], respond_to_include_private(metadata),
        metadata.values_at('unbound_reference', 'semantic_operation', 'method_table_self', 'visibilities', 'inherit', 'owner_scope'),
        metadata['method_name_prefixes']
      ]
    end

    def methods_in_blocker_scope(blocker)
      blocker_method_candidates(blocker).select { |node| node.method? && blocker_scope_matches_node?(blocker, node) }
    end

    def remove_uninvoked_implicit_calls
      return unless @blockers.any? { |blocker| possible_implicit_call?(blocker) }

      remove_blockers_matching(validate_retained: false) do |blocker|
        possible_implicit_call?(blocker) && blocker.metadata['resolution_store'] &&
          blocker.source == 'rta' && blocker.kind == :unknown_dispatch && blocker.scope_kind == :symbol &&
          blocker.caller_domain == :runtime && yield(blocker)
      end
    end

    private

    def possible_implicit_call?(blocker)
      blocker.metadata['possible_iteration'] || blocker.metadata['possible_conversion']
    end

    def blocker_method_candidates(blocker)
      return method_nodes if blocker_scope_match(blocker) == :glob

      case blocker.scope_kind.to_sym
      when :definition then exact_scope_values(blocker).filter_map { |id| nodes.exact(id) }
      when :symbol then exact_scope_values(blocker).flat_map { |id| definitions_for(id) }
      when :message then exact_scope_values(blocker).flat_map { |message| nodes_by_name.fetch(message, []) }
      else
        blocker.message ? nodes_by_name.fetch(blocker.message.to_s, []) : method_nodes
      end
    end

    def initialize_blocker_indexes
      @method_changes = {}
      @test_method_changes = Set.new
      @blocker_keys = Set.new
      @blocker_keys_by_object = {}.compare_by_identity
      @dispatch_blocker_scopes = {}
      @blockers_by_message = Hash.new { |hash, key| hash[key] = [] }
      @declaration_blocker_candidates = nil
      @message_blocker_order = {}.compare_by_identity
      @exact_blockers_by_scope = Hash.new do |scopes, kind|
        scopes[kind] = Hash.new { |values, value| values[value] = [] }
      end
      @unmessaged_exact_owner_blockers = []
      @glob_blockers_by_scope = Hash.new { |scopes, kind| scopes[kind] = [] }
    end

    def remove_blockers_matching(validate_retained: true, &)
      removed, retained = @blockers.partition(&)
      return if retained.length == @blockers.length

      removed.each do |blocker|
        key = @blocker_keys_by_object.delete(blocker)
        @blocker_keys.delete(key) if key
      end
      @blockers = retained
      rebuild_blocker_indexes(validate_retained: validate_retained)
      reset_dispatch if removed.any? { |blocker| blocker.kind == :dynamic_ancestry || method_change?(blocker) }
    end

    def rebuild_blocker_indexes(validate_retained: true)
      retained = @blockers
      return rebuild_blocker_indexes_without_validation(retained) unless validate_retained

      initialize_blocker_indexes
      @blockers = []
      retained.each { |blocker| add_blocker(blocker) }
    end

    def rebuild_blocker_indexes_without_validation(retained)
      retained_keys = @blocker_keys_by_object
      initialize_blocker_indexes
      @blockers = retained
      retained.each do |blocker|
        key = retained_keys.fetch(blocker) { blocker_key(blocker) }
        @blocker_keys.add?(key)
        @blocker_keys_by_object[blocker] = key
        index_blocker(blocker)
      end
    end

    def method_change?(blocker)
      case blocker.kind
      when :undef_method, :remove_method then true
      when :visibility_activation then blocker.message && blocker.metadata['visibility'] != 'public'
      end
    end

    def index_method_change(blocker)
      runtime = blocker.caller_domain == :runtime
      @test_method_changes << blocker.message unless runtime
      changes = (@method_changes[blocker.message] ||= {})
      kind = blocker.kind == :visibility_activation ? :visibility : :removed
      tables = (changes[kind] ||= {})
      owners = Array(blocker.metadata['owner_scope'])
      owners = [nil] if owners.empty?
      receiver = blocker.metadata['receiver_kind']
      %w[# .].each do |separator|
        next if separator == '#' && receiver == 'constant'
        next if separator == '.' && receiver == 'instance'

        scope = (tables[separator] ||= {})
        owners.each { |owner| scope[owner] ||= runtime }
      end
    end

    def changed_method_table?(tables, entries, test)
      return false unless tables

      entries.any? do |owner, separator|
        scope = tables[separator]
        scope && (scope[owner] || scope[nil] || (test && (scope.key?(owner) || scope.key?(nil))))
      end
    end

    def index_blocker(blocker)
      index_method_change(blocker) if method_change?(blocker)
      index_dispatch_blocker(blocker) if DISPATCH_BLOCKER_KINDS.include?(blocker.kind)
      kind = blocker.scope_kind.to_sym
      match = blocker_scope_match(blocker)
      if match == :glob
        @glob_blockers_by_scope[kind] << blocker
      else
        messages = blocker_index_messages(blocker)
        @message_blocker_order[blocker] = @message_blocker_order.length if kind == :symbol || messages.any?
        if messages.any?
          messages.each do |message|
            @blockers_by_message[message] << blocker
            @declaration_blocker_candidates&.delete(message)
          end
        elsif kind == :owner
          @unmessaged_exact_owner_blockers << blocker
        else
          exact_scope_values(blocker).each { |value| @exact_blockers_by_scope[kind][value] << blocker }
        end
      end
    end

    def index_dispatch_blocker(blocker)
      owners = case blocker.scope_kind
               when :global then [nil]
               when :owner then exact_scope_values(blocker)
               else return
               end
      scopes = (@dispatch_blocker_scopes[blocker.kind] ||= {})
      runtime = blocker.caller_domain == :runtime
      owners.each { |owner| scopes[owner] ||= runtime }
    end

    def dispatch_blocked?(owners, test:, kinds: DISPATCH_BLOCKER_KINDS)
      kinds.any? do |kind|
        scopes = @dispatch_blocker_scopes[kind]
        next false unless scopes

        # A nil owner represents global scope. Only tests may use non-runtime entries.
        scopes[nil] || (test && scopes.key?(nil)) || owners.any? { |owner| scopes[owner] || (test && scopes.key?(owner)) }
      end
    end

    def blocker_candidates(node)
      messages = message_blocker_candidates(node)
      symbols = @exact_blockers_by_scope[:symbol].fetch(node.symbol_id, [])
      candidates = merge_message_blockers(messages, symbols)
      candidates.concat(exact_scope_blocker_candidates(node))
      candidates.concat(unmessaged_owner_blocker_candidates(node))
      candidates.concat(glob_scope_blocker_candidates(node))
      candidates.uniq
    end

    def message_blocker_candidates(node)
      messages = @blockers_by_message.fetch(node.name, [])
      return messages if messages.length < 2

      @declaration_blocker_candidates ||= {}
      index = @declaration_blocker_candidates.fetch(node.name) do
        @declaration_blocker_candidates[node.name] = declaration_blockers_by_table(messages)
      end
      return messages unless index

      fallback, tables = index
      separator = node.kind == :singleton_method ? '.' : '#'
      scoped = tables.fetch([node.owner, separator], [])
      return scoped if fallback.empty?
      return fallback if scoped.empty?

      merge_message_blockers(fallback, scoped)
    end

    def merge_message_blockers(first, second)
      return first + second if first.empty? || second.empty?

      merged = []
      index = 0
      first.each do |blocker|
        order = @message_blocker_order.fetch(blocker)
        while index < second.length && @message_blocker_order.fetch(second[index]) < order
          merged << second[index]
          index += 1
        end
        merged << blocker
      end
      merged.concat(second.drop(index))
    end

    def declaration_blockers_by_table(blockers)
      fallback = []
      tables = Hash.new { |index, table| index[table] = [] }
      lookup_entries = {}
      blockers.each do |blocker|
        receiver_tables = declaration_receiver_tables(blocker)
        unless receiver_tables
          fallback << blocker
          next
        end

        entries = receiver_tables.flat_map do |table|
          lookup_entries[table] ||= begin
            owner, kind = table
            kind == :constant ? singleton_lookup_entries(owner) : cached_lookup_chain(owner).map { |candidate| [candidate, '#'] }
          end
        end
        entries.uniq.each { |entry| tables[entry] << blocker }
      end
      [fallback, tables] unless tables.empty?
    end

    def declaration_receiver_tables(blocker)
      return unless blocker.declaration_dependency?

      metadata = blocker.metadata
      case blocker.scope_kind.to_sym
      when :owner
        receiver = metadata['receiver_kind'] || metadata[:receiver_kind]
        owners = exact_scope_values(blocker)
      when :message
        receiver = metadata['receiver_kind']
        owners = Array(metadata['owner_scope'])
        # A dynamic receiver leaves every same-named definition in scope.
        return if owners.empty? || owners.any? { |owner| class_info(owner)&.dynamic }
      else
        return
      end
      return unless receiver.is_a?(String) || receiver.is_a?(Symbol)

      owners.flat_map { |owner| method_tables(blocker, owner, receiver.to_sym) }
    end

    def exact_scope_blocker_candidates(node)
      candidates = []
      candidates.concat(@exact_blockers_by_scope[:definition].fetch(node.graph_id, []))
      candidates.concat(@exact_blockers_by_scope[:message].fetch(node.name, []))
      namespace_scope_values(node.owner).each do |namespace|
        candidates.concat(@exact_blockers_by_scope[:namespace].fetch(namespace, []))
      end
      candidates.concat(@exact_blockers_by_scope[:file].fetch(node.file.to_s, []))
      candidates.concat(@exact_blockers_by_scope[:global].values.flatten)
      candidates
    end

    def unmessaged_owner_blocker_candidates(node)
      @unmessaged_exact_owner_blockers.select do |blocker|
        exact_scope_values(blocker).any? { |owner| blocker_owner_matches?(blocker, node, owner) }
      end
    end

    def namespace_scope_values(owner)
      parts = owner.to_s.split('::')
      parts.length.times.map { |index| parts.first(index + 1).join('::') }
    end

    def glob_scope_blocker_candidates(node)
      @glob_blockers_by_scope.values.flatten.select do |blocker|
        blocker_glob_scope_matches_node?(blocker, node)
      end
    end

    def blocker_index_messages(blocker)
      case blocker.scope_kind.to_sym
      when :symbol then []
      when :message then exact_scope_values(blocker)
      else [blocker.message&.to_s].compact
      end
    end

    def exact_scope_values(blocker)
      Array(blocker.scope_value).compact.map(&:to_s)
    end

    def blocker_key(blocker)
      metadata = blocker.metadata
      [
        blocker.kind.to_s,
        blocker.scope_kind.to_s,
        canonical_key_value(blocker.scope_value),
        canonical_key_value(blocker.source),
        metadata['file'] || metadata[:file],
        metadata['line'] || metadata[:line],
        metadata['caller_id'] || metadata[:caller_id],
        blocker.caller_domain.to_s,
        metadata['caller_kind'] || metadata[:caller_kind],
        metadata['receiver_kind'] || metadata[:receiver_kind],
        metadata['method_table_self'],
        metadata['synthetic_body_definition_id'],
        metadata['method_name_prefixes'] && canonical_key_value(metadata['method_name_prefixes']),
        metadata['method_name_affixes'] && canonical_key_value(metadata['method_name_affixes']),
        metadata['original_message'] || metadata[:original_message],
        metadata['call_site_id'] || metadata[:call_site_id],
        metadata['producer'] || metadata[:producer],
        metadata['producer_version'] || metadata[:producer_version],
        metadata['resolution_record_id'] || metadata[:resolution_record_id],
        metadata['evidence_id'] || metadata[:evidence_id],
        canonical_key_value(metadata['assumptions'] || metadata[:assumptions]),
        canonical_key_value(
          metadata['known_target_definition_ids'] || metadata[:known_target_definition_ids]
        ),
        blocker_scope_match(blocker).to_s,
        metadata.fetch('include_private') { metadata[:include_private] },
        blocker.message&.to_s,
        blocker.reason.to_s
      ].freeze
    end

    def canonical_key_value(value)
      return if nil.equal?(value)

      BoundedCanonicalizer.dump(value)
    end

    def canonical_blocker(blocker)
      [blocker, blocker_key(blocker)]
    rescue BoundedCanonicalizer::Error, SystemStackError => e
      sanitized = uncanonicalizable_blocker(blocker, e)
      [sanitized, blocker_key(sanitized)]
    end

    def uncanonicalizable_blocker(blocker, error)
      Blocker.new(
        kind: :blocker_invalid,
        scope_kind: :global,
        scope_value: '*',
        source: :blocker_store,
        reason: 'Analyzer blocker could not be canonicalized safely',
        suggested_action: :fix_analyzer,
        metadata: {
          'caller_domain' => safe_blocker_domain(blocker),
          'receiver_kind' => 'implicit',
          'original_kind' => blocker.kind.to_s,
          'original_source_type' => blocker.source.class.name.to_s,
          'canonicalization_error' => error.class.name
        }
      )
    end

    def safe_blocker_domain(blocker)
      blocker.caller_domain.to_s
    rescue StandardError, SystemStackError
      'runtime'
    end

    def blocker_matches_node?(blocker, node)
      !blocker_known_targets(blocker).include?(node.graph_id) && blocker_scope_matches_node?(blocker, node)
    end

    def blocker_scope_matches_node?(blocker, node)
      return false unless blocker_message_matches?(blocker, node)
      return false unless blocker_visibility_matches?(blocker, node)
      return blocker_glob_scope_matches_node?(blocker, node) if blocker_scope_match(blocker) == :glob

      values = Array(blocker.scope_value).compact.map(&:to_s)
      case blocker.scope_kind.to_sym
      when :definition
        values.include?(node.graph_id)
      when :owner
        values.any? { |owner| blocker_owner_matches?(blocker, node, owner) }
      when :namespace
        values.any? { |namespace| node.owner == namespace || node.owner&.start_with?("#{namespace}::") }
      when :file
        values.include?(node.file)
      when :symbol
        values.include?(node.symbol_id)
      when :message
        return true unless blocker.declaration_dependency? && blocker.metadata['receiver_kind']

        owners = Array(blocker.metadata['owner_scope'])
        return true if owners.empty?

        owners.any? do |owner|
          class_info(owner)&.dynamic || blocker_owner_matches?(blocker, node, owner)
        end
      when :global
        true
      else
        false
      end
    end

    def blocker_known_targets(blocker)
      metadata = blocker.metadata
      Array(metadata['known_target_definition_ids'] || metadata[:known_target_definition_ids]).map(&:to_s)
    end

    def blocker_message_matches?(blocker, node)
      return true if blocker.scope_kind.to_sym == :symbol
      if blocker.scope_kind.to_sym == :message && blocker_scope_match(blocker) == :glob
        return scope_patterns(blocker).any? { |pattern| File.fnmatch?(pattern, node.name) }
      end

      prefixes = blocker.metadata['method_name_prefixes'] if blocker.kind == :dynamic_unbound_method
      if prefixes.is_a?(Array) && prefixes.any? && blocker.message.nil? &&
         !nodes_by_name.key?('public_instance_methods') && !nodes_by_name.key?('start_with?') &&
         prefixes.all? { |prefix| prefix.is_a?(String) && prefix.ascii_only? }
        return node.name.start_with?(*prefixes)
      end

      blocker.message.nil? || blocker.message.to_s == node.name
    end

    def blocker_scope_match(blocker)
      value = blocker.metadata['scope_match'] || blocker.metadata[:scope_match] || :exact
      value.to_sym
    end

    def blocker_glob_scope_matches_node?(blocker, node)
      values = glob_scope_node_values(blocker.scope_kind.to_sym, node)
      return true if blocker.scope_kind.to_sym == :global

      scope_patterns(blocker).any? do |pattern|
        values.any? { |value| File.fnmatch?(pattern, value, File::FNM_PATHNAME | File::FNM_EXTGLOB) }
      end
    end

    def glob_scope_node_values(kind, node)
      case kind
      when :definition then [node.graph_id]
      when :symbol then [node.symbol_id]
      when :message then [node.name]
      when :owner then [node.owner].compact
      when :namespace then namespace_scope_values(node.owner)
      when :file then [node.file]
      else []
      end.map(&:to_s)
    end

    def scope_patterns(blocker)
      Array(blocker.scope_value).compact.map(&:to_s)
    end

    def blocker_visibility_matches?(blocker, node)
      return true if blocker.declaration_dependency? || VISIBILITY_INDEPENDENT_BLOCKERS.include?(blocker.kind.to_sym)

      metadata = blocker.metadata
      receiver_kind = (metadata['receiver_kind'] || metadata[:receiver_kind])&.to_sym
      if blocker.kind == :method_presence
        return false unless presence_visibility_matches?(blocker, node, receiver_kind)
        return true unless blocker.scope_kind == :message
        return node.kind == :instance_method unless receiver_kind == :constant

        return node.kind == :singleton_method || (metadata['inherit'] && node.kind == :instance_method)
      end

      original_message = (metadata['original_message'] || metadata[:original_message])&.to_s
      if metadata['unbound_reference'] || blocker.kind == :dynamic_unbound_method
        return false if metadata['unbound_reference'] == 'instance' && receiver_kind == :unknown && node.kind != :instance_method

        operation = original_message || metadata['semantic_operation']
        return operation != 'public_instance_method' || node.visibility == :public
      end
      return node.visibility == :public if original_message == 'public_send'
      return node.visibility == :public if original_message == 'public_method' && blocker.message != 'public_method'
      return true if %w[send __send__ method enum_for to_enum].include?(original_message)
      if original_message == 'respond_to?' && blocker.message != 'respond_to?'
        return node.visibility == :public || respond_to_include_private(metadata) != false
      end
      return true if %i[implicit self super].include?(receiver_kind)

      node.visibility != :private
    end

    def presence_visibility_matches?(blocker, node, receiver_kind)
      visibilities = blocker.metadata['visibilities']
      return true unless visibilities.is_a?(Array)
      return true if visibilities.include?(node.visibility.to_s)
      return false unless blocker.metadata['inherit']

      tables = if blocker.scope_kind == :owner
                 Array(blocker.scope_value).flat_map { |owner| method_tables(blocker, owner, receiver_kind) }
               else
                 [[node.owner, node.kind == :instance_method ? :instance : receiver_kind]]
               end
      tables.any? do |owner, kind|
        entries = if kind == :constant
                    singleton_lookup_entries(owner)
                  else
                    cached_lookup_chain(owner).map { |candidate| [candidate, '#'] }
                  end
        index = entries.index([node.owner, node.kind == :singleton_method ? '.' : '#'])
        next false unless index

        entries.drop(index + 1).any? do |candidate, separator|
          definitions_for("#{candidate}#{separator}#{node.name}").any? { |target| visibilities.include?(target.visibility.to_s) }
        end
      end
    end

    def respond_to_include_private(metadata)
      return metadata['include_private'] if metadata.key?('include_private')
      return metadata[:include_private] if metadata.key?(:include_private)

      false
    end

    def blocker_owner_matches?(blocker, node, owner)
      receiver_kind = (blocker.metadata['receiver_kind'] || blocker.metadata[:receiver_kind])&.to_sym
      if %i[dynamic_dispatch dynamic_unbound_method method_presence].include?(blocker.kind) ||
         (blocker.declaration_dependency? && receiver_kind)
        return method_tables(blocker, owner, receiver_kind).any? do |table_owner, kind|
          method_table_matches?(blocker, node, table_owner, kind)
        end
      end

      caller_kind = (blocker.metadata['caller_kind'] || blocker.metadata[:caller_kind])&.to_sym
      if receiver_kind == :constant || (%i[implicit self].include?(receiver_kind) && caller_kind == :singleton_method)
        return constant_owner_matches?(node, owner)
      end

      if receiver_kind == :super
        expected_kind = caller_kind == :singleton_method ? :singleton_method : :instance_method
        return node.kind == expected_kind && super_dispatch_owners(owner).include?(node.owner)
      end

      node.kind == :instance_method && instance_dispatch_owners(owner).include?(node.owner)
    end

    def method_tables(blocker, owner, kind)
      relationship = blocker.metadata['method_table_self']
      tables = if relationship
                 @dispatch.other_method_tables(owner, kind, relationship)
               else
                 []
               end
      return tables if blocker.kind == :dynamic_unbound_method && blocker.message

      [[owner, kind], *tables]
    end

    def method_table_matches?(blocker, node, owner, receiver_kind)
      if blocker.kind == :method_presence && !blocker.metadata['inherit']
        return false if receiver_kind == :instance && blocker.metadata['method_table_self'] == 'instance_singleton_class'

        expected_kind = receiver_kind == :constant ? :singleton_method : :instance_method
        return node.owner == owner && node.kind == expected_kind
      end

      if receiver_kind == :constant
        separator = node.kind == :singleton_method ? '.' : '#'
        return singleton_lookup_entries(owner).include?([node.owner, separator])
      end

      node.kind == :instance_method && cached_lookup_chain(owner).include?(node.owner)
    end

    def constant_owner_matches?(node, owner)
      return true if node.kind == :singleton_method && constant_dispatch_owners(owner).include?(node.owner)

      node.kind == :instance_method && Array(class_info(owner)&.extends).include?(node.owner)
    end

    def constant_dispatch_owners(owner)
      [owner, *ancestor_chain(owner), *Array(class_info(owner)&.extends)].compact.uniq
    end

    def super_dispatch_owners(owner)
      ancestor_chain(owner).flat_map { |candidate| cached_lookup_chain(candidate) }.uniq
    end

    def instance_dispatch_owners(owner)
      descendants_of(owner).flat_map { |candidate| cached_lookup_chain(candidate) }.uniq
    end
  end
end
