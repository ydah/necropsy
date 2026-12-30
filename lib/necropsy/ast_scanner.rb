# frozen_string_literal: true

require 'prism'
require 'forwardable'
require_relative 'ruby_protocols'
require_relative 'ast_scanner/definition_emitter'
require_relative 'ast_scanner/collection_flow'
require_relative 'ast_scanner/file_scanner'
require_relative 'ast_scanner/call_site_emitter'
require_relative 'ast_scanner/definition_creation'
require_relative 'ast_scanner/call_site_creation'
require_relative 'ast_scanner/traversal'
require_relative 'ast_scanner/method_lifecycle'
require_relative 'ast_scanner/value_definitions'
require_relative 'ast_scanner/method_definitions'
require_relative 'ast_scanner/dsl_rules'
require_relative 'ast_scanner/argument_recording'
require_relative 'ast_scanner/call_recording'
require_relative 'ast_scanner/references'
require_relative 'ast_scanner/ruby_semantics'

module Necropsy
  ScanResult = Data.define(
    :nodes,
    :call_sites,
    :instantiated_classes,
    :uncertainties,
    :class_infos,
    :entrypoint_hints,
    :file_statuses,
    :source_errors,
    :source_domains,
    :scope_diagnostics,
    :method_signatures,
    :semantic_blockers
  ) do
    def initialize(nodes:, call_sites:, instantiated_classes:, uncertainties:, class_infos:, entrypoint_hints:,
                   file_statuses: {}, source_errors: [], source_domains: {}, scope_diagnostics: {},
                   method_signatures: {}, semantic_blockers: [])
      super
    end
  end

  ScanState = Data.define(
    :nodes,
    :call_sites,
    :instantiated_classes,
    :uncertainties,
    :class_data,
    :entrypoint_hints,
    :file_statuses,
    :source_errors,
    :definition_ordinals,
    :call_site_ordinals,
    :module_function_sources,
    :deferred_module_functions,
    :method_signatures,
    :semantic_blockers,
    :constant_facts,
    :source_domains,
    :scope_diagnostics,
    :factory_methods,
    :convention_rules
  )

  class AstScanner
    extend Forwardable

    CallTraversal = Data.define(:receiver, :arguments, :block)
    UNKNOWN_CONSTANT_FACT = ValueFact.unknown(:unresolved_constant)
    EMPTY_ARGUMENT_NODES = [].freeze
    private_constant :EMPTY_ARGUMENT_NODES
    private_constant :UNKNOWN_CONSTANT_FACT
    ATTR_MACROS = %i[attr attr_reader attr_writer attr_accessor].freeze
    LITERAL_DEFINITION_MACROS = %i[define_method define_singleton_method].freeze
    NODE_PATTERN_MACROS = %i[def_node_matcher def_node_search].freeze
    DEFINITION_MACROS = (LITERAL_DEFINITION_MACROS + NODE_PATTERN_MACROS).freeze
    DYNAMIC_SENDS = %i[send public_send __send__].freeze
    DEFINE_METHOD_DISPATCH = [:define_method, *DYNAMIC_SENDS].freeze
    private_constant :DEFINE_METHOD_DISPATCH
    MODULE_RELATION_MACROS = %i[include prepend extend].freeze
    CORE_CONSTANTS = %w[Object Class Module Kernel Struct Data Array Hash Enumerable Comparable].freeze
    INHERITED_ARRAY_ITERATORS = %i[filter_map flat_map].freeze
    SINGLE_METHOD_CHANGES = %i[define_method alias_method].freeze
    MULTIPLE_METHOD_CHANGES = %i[attr attr_reader attr_accessor remove_method undef_method public protected private].freeze
    OPAQUE_METHOD_CHANGES = %i[include prepend extend eval class_eval class_exec module_eval module_exec instance_eval instance_exec].freeze
    BOUND_METHOD_LOOKUPS = %i[method public_method].freeze
    BOUND_METHOD_INVOCATIONS = %i[call [] ===].freeze
    REFLECTIVE_METHOD_CHANGES = (SINGLE_METHOD_CHANGES + MULTIPLE_METHOD_CHANGES + OPAQUE_METHOD_CHANGES + DYNAMIC_SENDS).freeze
    CONTAINER_METHOD_CALLS = (REFLECTIVE_METHOD_CHANGES + BOUND_METHOD_INVOCATIONS).freeze
    NESTED_CHANGES = /const_|remove_const|\b(?:lambda|#{(REFLECTIVE_METHOD_CHANGES + BOUND_METHOD_LOOKUPS).join('|')})\b/
    CONTAINER_METHOD_SELECTORS = (FlowInterpreter::ARRAY_METHODS + FlowInterpreter::CONTAINER_METHODS).freeze
    NESTED_CONTAINER_DECLARATIONS = /\b(?:alias|undef)\b|\bdef[\s\\]+(?:#{Regexp.union(CONTAINER_METHOD_SELECTORS.map(&:to_s))})(?!\w)/
    private_constant :INHERITED_ARRAY_ITERATORS, :SINGLE_METHOD_CHANGES, :MULTIPLE_METHOD_CHANGES, :OPAQUE_METHOD_CHANGES,
                     :BOUND_METHOD_LOOKUPS, :BOUND_METHOD_INVOCATIONS, :REFLECTIVE_METHOD_CHANGES, :CONTAINER_METHOD_CALLS, :NESTED_CHANGES,
                     :CONTAINER_METHOD_SELECTORS, :NESTED_CONTAINER_DECLARATIONS
    LIFECYCLE_HOOKS = {
      class: %w[inherited],
      new: %w[inherited],
      include: %w[append_features included],
      prepend: %w[prepend_features prepended],
      extend: %w[extend_object extended]
    }.freeze
    RAILS_CALLBACK_MACROS = %i[
      before_action after_action around_action
      before_validation after_validation before_save after_save around_save
      around_validation before_touch after_touch
      before_enqueue around_enqueue after_enqueue before_perform around_perform after_perform
      before_create after_create around_create before_update after_update around_update
      before_destroy after_destroy around_destroy after_commit after_rollback after_initialize after_find
      after_create_commit after_update_commit after_destroy_commit after_save_commit
      validate rescue_from helper_method
    ].freeze
    RAILS_GENERATED_METHOD_MACROS = %i[
      enum store store_accessor attribute class_attribute mattr_reader mattr_writer mattr_accessor
      cattr_reader cattr_writer cattr_accessor belongs_to has_one has_many scope
    ].freeze
    RAILS_RUNTIME_BLOCK_MACROS = %i[discard_on retry_on stream_for stream_from].freeze
    SIDEKIQ_RUNTIME_BLOCK_MACROS = %i[sidekiq_retries_exhausted sidekiq_retry_in].freeze
    VISIBILITY_MACROS = %i[public protected private public_class_method private_class_method].freeze
    METHOD_PRESENCE_QUERIES = {
      method_defined?: %w[public protected].freeze,
      public_method_defined?: %w[public].freeze,
      protected_method_defined?: %w[protected].freeze,
      private_method_defined?: %w[private].freeze
    }.freeze
    SYMBOL_REFERENCE_CALLS = %i[method public_method instance_method public_instance_method respond_to? try try!].freeze
    ANCESTRY_CONTROL_FLOW_TYPES = %i[
      and_node block_node case_match_node case_node else_node for_node if_node in_node lambda_node
      or_node rescue_modifier_node rescue_node unless_node until_node when_node while_node
    ].freeze
    RAILS_BUILTIN_VALIDATORS = %w[
      absence acceptance allow_blank allow_nil comparison confirmation exclusion format if inclusion length message numericality
      on presence strict uniqueness unless
    ].freeze

    Context = Struct.new(
      :namespace,
      :lexical_nesting,
      :owner,
      :current_caller_id,
      :current_method_name,
      :method_parameters,
      :method_captures,
      :shadowed_parameters,
      :dynamic_method_details,
      :current_kind,
      :root_id,
      :file,
      :relative_file,
      :test,
      :singleton_scope,
      :visibility,
      :module_function,
      :static_ancestry,
      :flow_result,
      :method_name_guard,
      keyword_init: true
    ) do
      attr_writer :argument_overrides
      attr_accessor :default_expression

      def static_declaration?
        static_ancestry && current_caller_id == root_id
      end

      def argument_fact(node)
        @argument_overrides&.[](node) || flow_result&.fact_for(node)
      end

      def source_digest(node)
        return @digest if node.equal?(@digest_source)

        @digest = DefinitionIdentity.body_digest(node).freeze
        @digest_source = node
        @digest
      end
    end

    def initialize(project:, files:, source_domains: nil, scope_diagnostics: {})
      @project = project
      @files = files
      @definition_macro_overrides = {}
      @accessor_overrides = {}
      @overridden_sends = Set.new
      @namespace_factories = {}
      @namespace_factory_overrides = []
      @lifecycle_declarations = []
      @method_lifecycle_events = []
      @method_lifecycle_relations = {}.compare_by_identity
      @state = ScanState.new(
        nodes: [],
        call_sites: [],
        instantiated_classes: Set.new,
        uncertainties: Hash.new { |hash, key| hash[key] = [] },
        class_data: {},
        entrypoint_hints: [],
        file_statuses: {},
        source_errors: [],
        definition_ordinals: Hash.new(0),
        call_site_ordinals: Hash.new(0),
        module_function_sources: {},
        deferred_module_functions: {},
        method_signatures: {},
        semantic_blockers: [],
        constant_facts: {},
        source_domains: source_domains || files.to_h { |file| [project.relative_path(file), :analyze] },
        scope_diagnostics: scope_diagnostics,
        factory_methods: project.config.factory_methods.to_set(&:to_s),
        convention_rules: ConventionRules.new
      )
      @definition_emitter = DefinitionEmitter.new(state: @state)
      @call_site_emitter = CallSiteEmitter.new(state: @state)
      @ruby_semantics = RubySemantics.new(
        state: @state,
        record_semantic_blocker: method(:record_semantic_blocker)
      )
      @dsl_rules = DslRules.new(self)
    end

    def scan(parsed_files: {})
      ordered_files = files.sort_by { |file| project.relative_path(file) }
      constant_fact_failures = collect_constant_facts(ordered_files, parsed_files)
      resolve_accessor_overrides
      ordered_files.each { |file| scan_file(file, parsed_files[file]) }
      constant_fact_failures.each do |relative, error|
        next if file_statuses[relative] == :failed

        record_source_failure(DefinitionIdentity.file_root_id(relative_path: relative), relative, error)
      end
      record_lifecycle_callbacks
      record_method_lifecycle_callbacks
      record_convention_callbacks
      resolve_deferred_module_function_sources
      copy_module_function_call_sites
      ScanResult.new(
        nodes: nodes,
        call_sites: call_sites,
        instantiated_classes: instantiated_classes,
        uncertainties: uncertainties,
        class_infos: class_infos,
        entrypoint_hints: entrypoint_hints.uniq,
        file_statuses: file_statuses,
        source_errors: source_errors,
        source_domains: source_domains,
        scope_diagnostics: scope_diagnostics,
        method_signatures: method_signatures,
        semantic_blockers: semantic_blockers.sort_by { |blocker| BoundedCanonicalizer.dump(blocker.to_h) }
      )
    end

    private

    def collect_constant_facts(files, parsed_files)
      failures = {}
      @unresolved_constant_writes = Set.new
      @uncertain_constant_ancestry = Set.new
      @const_get_overrides = Set.new
      @container_method_changes = []
      @native_array_methods = []
      @core_container_overrides = nil
      @dynamic_const_get_override = false
      @const_get_lookup = method(:reflected_constant_fact)
      @constant_mixins = {}
      @constant_prepends = Set.new
      indexed_writes = files.flat_map do |file|
        writes = []
        parsed = parsed_files.fetch(file) { Prism.parse(File.read(file)) }
        index_constants(parsed.value, [], writes, file)
        writes
      rescue SystemCallError, IOError, EncodingError, SystemStackError => e
        failures[project.relative_path(file)] = e
        []
      end
      resolve_constant_mixins(indexed_writes)
      writes = {}
      indexed_writes.each do |target, value, nesting, file|
        name = constant_write_name(target, nesting, pending: writes)
        if name
          (writes[name] ||= []) << [value, nesting, file]
        else
          @unresolved_constant_writes << target.name.to_s
        end
      end
      writes.each_key { |name| constant_facts[name] = UNKNOWN_CONSTANT_FACT }
      resolve_namespace_factory_overrides
      writes.each do |name, assignments|
        if assignments.size > 1 && assignments.any? { |value, _, _| namespace_factory_receiver(value) }
          production = assignments.reject { |_, _, file| project.test_file?(file) }
          assignments = production if production.any?
        end
        constant_facts[name] = assignments.reduce(nil) do |current, (value, nesting, file)|
          break UNKNOWN_CONSTANT_FACT unless value

          factory = assignments.one? && index_namespace_factory(name, value, nesting, file)
          fact = if factory || struct_or_data_definition?(value, nesting)
                   ValueFact.new(kind: :class_object, values: [name], origin: :constant)
                 else
                   flow_result_for(value, nesting).return_fact
                 end
          break UNKNOWN_CONSTANT_FACT unless fact.exact && (current.nil? || current == fact)

          fact
        end
        resolve_factory_alias(name, constant_facts[name])
      rescue EncodingError, SystemStackError
        next
      end
      @native_array_methods, @core_container_overrides = native_container_methods
      failures
    end

    def resolve_constant_mixins(writes)
      return if @constant_mixins.empty?

      declarations = class_data.keys.group_by { |namespace| namespace.split('::').last }
      writes.each { |target, _, _| declarations.delete(target.name.to_s) }
      @constant_mixins.transform_values! do |references|
        references.uniq.map do |name, nesting|
          candidates = declarations[name]
          next unless candidates&.one?

          candidate = candidates.first
          candidate if candidate == name || nesting.any? { |namespace| candidate == "#{namespace}::#{name}" }
        end
      end
    end

    def flow_result_for(node, nesting, parameters: nil, captures: nil, parameter_owner: nil, &)
      FlowInterpreter.new(
        constant_resolver: ->(constant) { resolve_candidate_group(constant_candidates(constant, nesting)) },
        constant_lookup: ->(constant) { constant_fact_for(constant, nesting) },
        const_get_lookup: @const_get_lookup,
        native_array_iterators: @native_array_methods,
        core_container_overrides: @core_container_overrides,
        native_raise: !@raise_overridden,
        native_lambda: !@lambda_overridden,
        on_uncertain_join: @collection_flow&.method(:record_join),
        allow_constant_writes: false
      ).analyze(node, parameters: parameters, captures: captures, parameter_owner: parameter_owner, &)
    end

    def scan_file(file, parsed)
      @collection_flow = CollectionFlow.new(custom_nil_splat: class_data.key?('NilClass'))
      FileScanner.new(
        project: project,
        file: file,
        state: state,
        definition_emitter: definition_emitter,
        flow_result: ->(node, context) { flow_result_for(node, context.lexical_nesting) },
        visit: method(:visit),
        record_parse_errors: method(:record_parse_errors),
        record_source_failure: method(:record_source_failure)
      ).scan(parsed)
      @collection_flow.link_reads
    ensure
      @collection_flow = nil
      @parameter_bindings = nil
      @parameter_default_facts = nil
    end

    def index_constants(node, nesting, writes, file, conditional: false, owner: nesting.first)
      case node
      when nil
        return
      when Prism::DefNode
        index_dispatch_override(node.name)
        if indexed_macro?(node.name) && (!conditional || !DEFINE_METHOD_DISPATCH.include?(node.name))
          index_macro_override(node, node.receiver, nesting, owner, file)
        end
        mark_const_get_override(node.receiver, nesting, owner) if node.name == :const_get
        target = "::#{owner}" if owner
        index_container_method_declaration(node, nesting, target)
        index_nested_changes(node, nesting, container_method_target(node.receiver, target) || target, declaration_target: target)
        return
      when Prism::SingletonClassNode
        index_singleton_macros(node.body, node.expression, nesting, owner, file)
        mark_const_get_override(node.expression, nesting, owner)
        index_nested_changes(node, nesting, ("::#{owner}" if owner))
        return
      when Prism::AliasMethodNode
        index_dispatch_override(method_name_literal(node.new_name))
        mark_const_get_override(nil, nesting, owner) if !literal_name?(node.new_name) || node.new_name.unescaped == 'const_get'
        index_enumerator_alias(owner, node.new_name, node.old_name)
        index_container_method_declaration(node, nesting, "::#{owner}") if owner
      when Prism::UndefNode
        index_container_method_declaration(node, nesting, "::#{owner}") if owner
      when Prism::ClassNode, Prism::ModuleNode
        child_namespace = qualify_constant(constant_name(node.constant_path), nesting.first)
        if child_namespace
          writes << [node.constant_path, nil, nesting, file] if conditional
          data = class_record(child_namespace)
          (data[:declarations] ||= []) << [file, node.location.start_offset]
          if node.is_a?(Prism::ClassNode) && (node.superclass || data[:superclass_candidates].empty?)
            candidates = superclass_candidates(node.superclass, child_namespace, nesting)
            data[:superclass_candidates] = candidates
            @uncertain_constant_ancestry << child_namespace if node.superclass && candidates.empty?
          end
        end
        return index_constants(node.body, [child_namespace, *nesting].compact.uniq, writes, file, conditional: conditional)
      when Prism::ConstantWriteNode
        name = qualify_constant(node.name.to_s, nesting.first)
        class_record(name) if struct_or_data_definition?(node.value, nesting)
        writes << [node, conditional ? nil : node.value, nesting, file]
        owner = name if namespace_factory_receiver(node.value) && node.value.block
      when Prism::ConstantPathWriteNode
        writes << [node.target, conditional ? nil : node.value, nesting, file]
        owner = constant_write_name(node.target, nesting) if namespace_factory_receiver(node.value) && node.value.block
      when Prism::ConstantTargetNode, Prism::ConstantPathTargetNode,
           Prism::ConstantAndWriteNode, Prism::ConstantOrWriteNode, Prism::ConstantOperatorWriteNode
        writes << [node, nil, nesting, file]
      when Prism::ConstantPathAndWriteNode, Prism::ConstantPathOrWriteNode, Prism::ConstantPathOperatorWriteNode
        writes << [node.target, nil, nesting, file]
      when Prism::CallNode
        record_constant_mutation(node)
        index_container_method_call(node, nesting, ("::#{owner}" if owner)) if CONTAINER_METHOD_CALLS.include?(node.name)
        case node.name
        when :extend, :class_eval, :module_eval, :instance_eval, :class_exec, :module_exec, :instance_exec
          mark_const_get_override(node.receiver, nesting, owner)
        when :define_singleton_method, :alias_method, :define_method
          index_dispatch_override(method_name_literal(arguments(node).first))
          method_name = literal_argument(node, index: 0)
          mark_const_get_override(node.receiver, nesting, owner) if [nil, 'const_get'].include?(method_name)
          index_macro_override(node, node.receiver, nesting, owner, file) if method_name == 'new' && node.name != :alias_method
          index_enumerator_alias(owner, arguments(node)[0], arguments(node)[1]) if node.name == :alias_method && !node.receiver
        when :include, :prepend
          mark_const_get_override(node.receiver, nesting, owner) if node.receiver && !node.receiver.is_a?(Prism::SelfNode)
        end
        if owner && %i[include prepend].include?(node.name) && (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode))
          mixins = (@constant_mixins[owner] ||= [])
          @constant_prepends << owner if node.name == :prepend
          Array(node.arguments&.arguments).each do |argument|
            name = argument.is_a?(Prism::ConstantReadNode) ? argument.name.to_s : nil
            mixins << [name, nesting]
          end
        end
      end

      # Statements nested inside an expression can depend on runtime control flow.
      conditional ||= !node.is_a?(Prism::ProgramNode) && !node.is_a?(Prism::StatementsNode)
      node.compact_child_nodes.each { |child| index_constants(child, nesting, writes, file, conditional: conditional, owner: owner) }
    end

    def index_dispatch_override(name)
      @raise_overridden = true if name == :raise
      @lambda_overridden = true if name == :lambda
      @overridden_sends << name if DYNAMIC_SENDS.include?(name)
    end

    def method_name_literal(node)
      node.unescaped.to_sym if literal_name?(node)
    end

    def index_container_method_declaration(node, nesting, target)
      return unless target

      names = case node
              when Prism::DefNode
                return if node.receiver || !CONTAINER_METHOD_SELECTORS.include?(node.name)

                [node.name]
              when Prism::AliasMethodNode then [method_name_literal(node.new_name)]
              when Prism::UndefNode then node.names.map { |name| method_name_literal(name) }
              end
      index_container_method_changes(target, nesting, names)
    end

    def container_method_target(receiver, self_target)
      receiver.nil? || receiver.is_a?(Prism::SelfNode) ? self_target : constant_name(receiver)
    end

    def index_container_method_call(node, nesting, self_target)
      name = node.name
      receiver = node.receiver
      if BOUND_METHOD_INVOCATIONS.include?(name)
        return unless receiver.is_a?(Prism::CallNode) && BOUND_METHOD_LOOKUPS.include?(receiver.name)

        name = method_name_literal(arguments(receiver).first)
        receiver = receiver.receiver
      end
      target = container_method_target(receiver, self_target)
      return unless target

      offset = 0
      if DYNAMIC_SENDS.include?(name)
        name = method_name_literal(arguments(node).first)
        offset = 1
      end
      names = case name
              when *SINGLE_METHOD_CHANGES then [method_name_literal(arguments(node)[offset])]
              when *MULTIPLE_METHOD_CHANGES then arguments(node).drop(offset).map { |arg| method_name_literal(arg) }
              when nil, *OPAQUE_METHOD_CHANGES, *DYNAMIC_SENDS then CONTAINER_METHOD_SELECTORS
              else return
              end
      index_container_method_changes(target, nesting, names)
    end

    def index_container_method_changes(target, nesting, names)
      selectors = names.include?(nil) ? CONTAINER_METHOD_SELECTORS : CONTAINER_METHOD_SELECTORS & names
      @container_method_changes << [target, nesting, selectors] unless selectors.empty?
    end

    def native_container_methods
      return [FlowInterpreter::ARRAY_METHODS, {}] if @container_method_changes.empty?

      invalidated = Set.new
      overrides = { 'array' => Set.new, 'hash' => Set.new }
      @container_method_changes.each do |name, nesting, selectors|
        owner = name.delete_prefix('::').delete_prefix('Object::')
        fact = constant_fact_for(name, nesting)
        targets = [owner, *fact.values]
        if targets.include?('Array') || fact.kind == :unknown
          invalidated.merge(selectors)
          # These Enumerable implementations call each to obtain their elements.
          invalidated.merge(INHERITED_ARRAY_ITERATORS) if selectors.include?(:each)
        elsif targets.include?('Enumerable')
          invalidated.merge(selectors & INHERITED_ARRAY_ITERATORS)
        end

        inherited = targets.intersect?(%w[Object Kernel BasicObject]) || fact.kind == :unknown
        overrides['array'].merge(selectors) if inherited || targets.intersect?(%w[Array Enumerable])
        overrides['hash'].merge(selectors) if inherited || targets.intersect?(%w[Hash Enumerable])
      end
      [FlowInterpreter::ARRAY_METHODS - invalidated.to_a, overrides]
    end

    def index_enumerator_alias(owner, name, original)
      return unless owner && literal_name?(name) && literal_name?(original) && RubyProtocols::ENUMERATOR_FACTORIES.include?(original.unescaped)

      @enumerator_aliases ||= {}
      (@enumerator_aliases[owner] ||= {})[name.unescaped] = original.unescaped
    end

    def constant_write_name(target, nesting, pending: nil)
      unless target.is_a?(Prism::ConstantPathNode) || target.is_a?(Prism::ConstantPathTargetNode)
        return qualify_constant(target.name.to_s, nesting.first)
      end
      return target.name.to_s unless target.parent

      prefix = constant_name(target.parent)
      return unless prefix

      owner = constant_namespace(constant_fact_for(prefix, nesting))
      return unless class_data.key?(owner) || pending_namespace_factory?(pending&.fetch(owner, nil))

      "#{owner}::#{target.name}"
    end

    def mark_const_get_override(receiver, nesting, owner)
      receiver = receiver.receiver if receiver.is_a?(Prism::CallNode) && receiver.name == :singleton_class
      if !receiver || receiver.is_a?(Prism::SelfNode)
        @const_get_overrides << owner
      elsif (name = constant_name(receiver))
        @const_get_overrides.merge(constant_candidates(name, nesting))
      else
        @dynamic_const_get_override = true
      end
    end

    def record_constant_mutation(node)
      if DYNAMIC_SENDS.include?(node.name)
        return unless %w[const_set remove_const].include?(literal_argument(node, index: 0))

        name = literal_argument(node, index: 1)
      elsif %i[const_set remove_const].include?(node.name)
        name = literal_argument(node, index: 0)
      else
        return
      end
      if name
        @unresolved_constant_writes << name
      else
        @dynamic_const_get_override = true
      end
    end

    def index_nested_changes(node, nesting, self_target, declaration_target: self_target)
      source = node.slice
      return unless NESTED_CHANGES.match?(source) || (declaration_target && NESTED_CONTAINER_DECLARATIONS.match?(source))

      if node.is_a?(Prism::SingletonClassNode)
        singleton_target = container_method_target(node.expression, self_target)
        self_target = declaration_target = nil
      end

      pending = node.compact_child_nodes
      until pending.empty?
        child = pending.pop
        case child
        when Prism::CallNode
          record_constant_mutation(child)
          index_container_method_call(child, nesting, self_target) if CONTAINER_METHOD_CALLS.include?(child.name)
          if %i[define_singleton_method alias_method define_method].include?(child.name)
            name = method_name_literal(arguments(child).first)
            index_dispatch_override(name)
            @dynamic_const_get_override = true if name == :const_get
          end
        when Prism::DefNode
          index_dispatch_override(child.name)
          @dynamic_const_get_override = true if child.name == :const_get
          if singleton_target && !child.receiver
            # The installed method receives the object, while declarations remain in the singleton class.
            index_nested_changes(child, nesting, singleton_target, declaration_target: nil)
            next
          end
          index_container_method_declaration(child, nesting, declaration_target)
        when Prism::AliasMethodNode, Prism::UndefNode
          index_dispatch_override(method_name_literal(child.new_name)) if child.is_a?(Prism::AliasMethodNode)
          index_container_method_declaration(child, nesting, declaration_target)
        when Prism::SingletonClassNode
          index_nested_changes(child, nesting, self_target)
          next
        end
        pending.concat(child.compact_child_nodes)
      end
    end

    def builtin_const_get?(owner)
      return false if @dynamic_const_get_override || @constant_mixins.key?('Class') || @constant_prepends.include?('Module')

      seen = Set.new(%w[Module Class])
      loop do
        return false if !seen.add?(owner) || @uncertain_constant_ancestry.include?(owner)
        break if %w[Object BasicObject].include?(owner)

        parents = class_data.dig(owner, :superclass_candidates)
        return false unless parents
        break if parents.empty?

        key = known_constant_key(parents) || parents.last
        owner = constant_namespace(fact_for_constant_key(key))
      end

      return false if @const_get_overrides.intersect?(seen)

      @const_get_overrides.none? do |name|
        fact = constant_facts[name]
        fact && (!fact.exact_class_object? || fact.values.any? { |value| seen.include?(value) })
      end
    end

    def reflected_constant_fact(owner, name, inherit)
      return UNKNOWN_CONSTANT_FACT unless builtin_const_get?(owner)

      owner = 'Object' if name.start_with?('::')
      fact = nil
      name.delete_prefix('::').split('::').each do |segment|
        return UNKNOWN_CONSTANT_FACT unless owner && !@unresolved_constant_writes.include?(segment)

        key = owner == 'Object' ? segment : "#{owner}::#{segment}"
        fact = if constant_facts.key?(key) || class_data.key?(key)
                 fact_for_constant_key(key)
               elsif inherit
                 ancestral_constant_fact(owner, segment, qualified: true)
               end
        return UNKNOWN_CONSTANT_FACT unless fact

        owner = constant_namespace(fact)
      end
      return UNKNOWN_CONSTANT_FACT unless fact.exact_class_object? && fact.values.all? { |value| class_data.key?(value) }

      fact
    end

    def constant_fact_for(name, nesting)
      return lexical_constant_fact(name, nesting) unless name.include?('::')

      head, *path = name.delete_prefix('::').split('::')
      return UNKNOWN_CONSTANT_FACT unless head

      fact = lexical_constant_fact(head, name.start_with?('::') ? [] : nesting)
      path.each do |segment|
        owner = constant_namespace(fact)
        return UNKNOWN_CONSTANT_FACT unless owner

        fact = qualified_constant_fact(owner, segment)
      end
      fact
    end

    def lexical_constant_fact(name, nesting)
      return UNKNOWN_CONSTANT_FACT if @unresolved_constant_writes.include?(name)
      return fact_for_constant_key(name) if nesting.empty?

      key = known_constant_key(nesting.map { |namespace| "#{namespace}::#{name}" })
      return fact_for_constant_key(key) if key

      owner = nesting.first
      ancestral_constant_fact(owner, name, qualified: false) ||
        fact_for_constant_key(CORE_CONSTANTS.include?(name) || known_constant_key([name]) ? name : "#{owner}::#{name}")
    end

    def known_constant_key(candidates)
      candidates.find { |key| constant_facts.key?(key) || class_data.key?(key) }
    end

    def fact_for_constant_key(key)
      constant_facts.fetch(key) { ValueFact.new(kind: :class_object, values: [key], origin: :constant) }
    end

    def constant_namespace(fact)
      return unless fact.exact_class_object? && fact.values.one?

      fact.values.first
    end

    def qualified_constant_fact(owner, name)
      return UNKNOWN_CONSTANT_FACT if @unresolved_constant_writes.include?(name)

      ancestral_constant_fact(owner, name, qualified: true) || fact_for_constant_key("#{owner}::#{name}")
    end

    def ancestral_constant_fact(owner, name, qualified:)
      origin = owner
      seen = Set.new
      while seen.add?(owner)
        if owner != origin && @constant_prepends.include?(owner) && mixin_may_shadow_constant?(owner, name, qualified: qualified)
          return UNKNOWN_CONSTANT_FACT
        end

        key = "#{owner}::#{name}"
        return fact_for_constant_key(key) if constant_facts.key?(key) || class_data.key?(key)
        return UNKNOWN_CONSTANT_FACT if @uncertain_constant_ancestry.include?(owner)
        return UNKNOWN_CONSTANT_FACT if mixin_may_shadow_constant?(owner, name, qualified: qualified)

        parent_key = known_constant_key(Array(class_data[owner]&.fetch(:superclass_candidates)))
        break unless parent_key

        owner = constant_namespace(fact_for_constant_key(parent_key))
        return UNKNOWN_CONSTANT_FACT unless owner
        break if qualified && owner == 'Object'
      end
      nil
    end

    def mixin_may_shadow_constant?(owner, name, qualified:)
      mixins = @constant_mixins[owner]
      mixins && (qualified || mixins.any? { |mixin| !mixin || ancestral_constant_fact(mixin, name, qualified: true) })
    end

    def handled_call(receiver: true, arguments: true, block: false)
      CallTraversal.new(receiver: receiver, arguments: arguments, block: block)
    end

    attr_reader :project, :files, :state, :definition_emitter, :call_site_emitter, :ruby_semantics, :dsl_rules

    %i[
      handle_module_relation handle_rails_callback handle_graphql_field handle_generated_methods handle_attr_macro
      handle_delegate handle_forwardable
    ].each do |method_name|
      define_method(method_name) do |*args, **kwargs|
        dsl_rules.send(method_name, *args, **kwargs)
      end
    end

    %i[
      classify_receiver literal_argument literal_name?
      symbol_arguments arguments keyword_value keyword_keys literal_value method_signature call_arguments
      incomplete_arguments constant_name qualify_constant record_class_info implicit_superclass_candidates superclass_candidates
      class_record class_infos resolve_candidate_groups resolve_candidate_group ancestry_candidates constant_candidates inherited_namespaces
    ].each do |method_name|
      define_method(method_name) do |*args, **kwargs|
        ruby_semantics.public_send(method_name, *args, **kwargs)
      end
    end

    def_delegators :state, :nodes, :call_sites, :instantiated_classes, :uncertainties, :class_data,
                   :entrypoint_hints, :file_statuses, :source_errors, :definition_ordinals,
                   :module_function_sources, :deferred_module_functions, :call_site_ordinals,
                   :source_domains, :scope_diagnostics, :method_signatures, :semantic_blockers,
                   :constant_facts, :factory_methods, :convention_rules
  end
end
