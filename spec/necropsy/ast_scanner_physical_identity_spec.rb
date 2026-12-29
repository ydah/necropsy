# frozen_string_literal: true

RSpec.describe Necropsy::AstScanner do
  def definitions(scan, symbol_id)
    scan.nodes.select { |node| node.symbol_id == symbol_id }
  end

  def scan_in_order(root, files)
    project = project_for(root)
    described_class.new(project: project, files: files.map { |file| File.join(root, file) }).scan
  end

  it 'preserves reopened definitions across files and gives their call sites physical callers' do
    files = {
      'lib/first.rb' => "class Reopened\n  def call\n    first_target\n  end\nend\n",
      'lib/second.rb' => "class Reopened\n  def call\n    second_target\n  end\nend\n"
    }

    with_project(files: files) do |root|
      scan = scan_project(root)
      reopened = definitions(scan, 'Reopened#call')

      expect(reopened.map(&:file)).to eq(%w[lib/first.rb lib/second.rb])
      expect(reopened.map(&:graph_id).uniq.length).to eq(2)
      expect(scan.call_sites.select { |site| %w[first_target second_target].include?(site.message) }).to contain_exactly(
        have_attributes(caller_id: reopened[0].graph_id, message: 'first_target'),
        have_attributes(caller_id: reopened[1].graph_id, message: 'second_target')
      )
      expect(scan.call_sites.select { |site| %w[first_target second_target].include?(site.message) }
                            .map(&:call_site_id).uniq.length).to eq(2)
    end
  end

  it 'assigns deterministic ordinals to identical definitions in one file' do
    source = <<~RUBY
      class Repeated
        def call
          helper
        end

        def call
          helper
        end
      end
    RUBY

    with_project(files: { 'lib/repeated.rb' => source }) do |root|
      repeated = definitions(scan_project(root), 'Repeated#call')

      expect(repeated.map(&:ordinal)).to eq([1, 2])
      expect(repeated.map(&:body_digest).uniq.length).to eq(1)
      expect(repeated.map(&:graph_id).uniq.length).to eq(2)
    end
  end

  it 'distinguishes identical calls on the same source line' do
    source = 'class SameLine; def run; helper; helper; end; end'

    with_project(files: { 'lib/same_line.rb' => source }) do |root|
      sites = scan_project(root).call_sites.select { |site| site.message == 'helper' }

      expect(sites.length).to eq(2)
      expect(sites.map(&:line).uniq).to contain_exactly(1)
      expect(sites.map(&:caller_definition_id).uniq.length).to eq(1)
      expect(sites.map(&:call_site_id).uniq.length).to eq(2)
    end
  end

  it 'uses physical caller ids for aliases and module-function copies' do
    source = <<~RUBY
      module Tools
        def work
          helper
        end
        alias backup work
        module_function :work
      end
    RUBY

    with_project(files: { 'lib/tools.rb' => source }) do |root|
      scan = scan_project(root)
      backup = definitions(scan, 'Tools#backup').fetch(0)
      instance = definitions(scan, 'Tools#work').fetch(0)
      module_copy = definitions(scan, 'Tools.work').fetch(0)
      instance_site = scan.call_sites.find { |site| site.caller_id == instance.graph_id && site.message == 'helper' }
      copied_site = scan.call_sites.find { |site| site.caller_id == module_copy.graph_id && site.message == 'helper' }

      expect(scan.call_sites).to include(
        have_attributes(caller_id: backup.graph_id, message: 'work'),
        have_attributes(caller_id: module_copy.graph_id, message: 'helper')
      )
      expect([backup, module_copy]).to all(satisfy { |node| node.graph_id.start_with?('def:v1:') })
      expect(copied_site.call_site_id).not_to eq(instance_site.call_site_id)
      expect(copied_site.call_site_id).to eq(
        Necropsy::CallSiteIdentity.derived_id(
          parent_call_site_id: instance_site.call_site_id,
          derivation: :module_function,
          caller_definition_id: module_copy.graph_id,
          message: instance_site.message
        )
      )
      expect(copied_site.metadata).to include(
        'derived_from_call_site_id' => instance_site.call_site_id,
        'derived_via' => 'module_function'
      )
    end
  end

  it 'binds an unconditional same-file alias to the physical implementation active at that point' do
    source = <<~RUBY
      class AliasedImplementation
        def work
          old_body
        end
        alias backup work
        def work
          new_body
        end
      end
    RUBY

    with_project(files: { 'lib/aliased_implementation.rb' => source }) do |root|
      scan = scan_project(root)
      graph = graph_for_scan(scan)
      works = definitions(scan, 'AliasedImplementation#work')
      backup = definitions(scan, 'AliasedImplementation#backup').fetch(0)
      alias_site = scan.call_sites.find { |site| site.caller_id == backup.graph_id && site.message == 'work' }

      expect(alias_site.metadata.fetch('physical_target_definition_id')).to eq(works.first.graph_id)
      expect(graph.method_lookup(alias_site)).to have_attributes(
        status: :complete,
        targets: [works.first],
        reason: 'physical_definition_relation'
      )
    end
  end

  it 'applies inline class method modifiers to the receiver of the modifier' do
    source = <<~RUBY
      class Other
        def self.work; end
      end
      class Service
        private_class_method def self.build; end
        private_class_method(
          def self.prepare; end
        )
        public_class_method def self.release; end
        Other.private_class_method def self.work; end
      end
    RUBY

    with_project(files: { 'lib/service.rb' => source }) do |root|
      scan = scan_project(root)
      expect(definitions(scan, 'Service.build').first.visibility).to eq(:private)
      expect(definitions(scan, 'Service.prepare').first.visibility).to eq(:private)
      expect(definitions(scan, 'Service.release').first.visibility).to eq(:public)
      expect(definitions(scan, 'Service.work').first.visibility).to eq(:public)
      expect(definitions(scan, 'Other.work').first.visibility).to eq(:private)
    end
  end

  it 'keeps runtime visibility names scoped to the correct method table' do
    source = <<~RUBY
      class Service
        def build; end
        private_class_method def self.build; end
        name = ENV.fetch("PUBLIC_METHOD")
        public_class_method name
        def run; end
      end
    RUBY

    with_project(files: { 'lib/service.rb' => source }) do |root|
      scan = scan_project(root)
      graph = graph_for_scan(scan)
      expect(graph.matching_blockers('Service.build')).to include(have_attributes(kind: :visibility_activation))
      expect(graph.matching_blockers('Service#build')).to be_empty
      expect(definitions(scan, 'Service#run').first.visibility).to eq(:public)
    end
  end

  it 'applies named modifiers to their receiver without changing subsequent definitions' do
    source = <<~RUBY
      class Vendor
        def self.submit; end
        def self.deliver; end
        def perform; end
        private "perform"
        def run; end
        def send_now; end
        def send_later; end
        protected [:send_now, "send_later"]
      end
      class Host
        def self.submit; end
        Vendor.private_class_method :submit
        Vendor.private_class_method "deliver"
      end
    RUBY

    with_project(files: { 'lib/vendor.rb' => source }) do |root|
      scan = scan_project(root)
      expect(definitions(scan, 'Vendor.submit').first.visibility).to eq(:private)
      expect(definitions(scan, 'Vendor.deliver').first.visibility).to eq(:private)
      expect(definitions(scan, 'Host.submit').first.visibility).to eq(:public)
      expect(definitions(scan, 'Vendor#perform').first.visibility).to eq(:private)
      expect(definitions(scan, 'Vendor#run').first.visibility).to eq(:public)
      expect(definitions(scan, 'Vendor#send_now').first.visibility).to eq(:protected)
      expect(definitions(scan, 'Vendor#send_later').first.visibility).to eq(:protected)
    end
  end

  it 'resolves class visibility calls through local and constant aliases' do
    source = <<~RUBY
      class Job
        def self.run; end
        def self.work; end
      end
      TARGET = Job
      TARGET.private_class_method :run
      klass = Job
      klass.private_class_method :work
    RUBY

    with_project(files: { 'lib/aliases.rb' => source }) do |root|
      scan = scan_project(root)
      expect(definitions(scan, 'Job.run').first.visibility).to eq(:private)
      expect(definitions(scan, 'Job.work').first.visibility).to eq(:private)
    end
  end

  it 'preserves calls to an overridden visibility modifier and its helper' do
    source = <<~RUBY
      class Job
        def self.private_class_method(*args); helper; end
        def self.helper; :done; end
        def self.perform; end
      end
    RUBY
    files = {
      'lib/job.rb' => source,
      'bin/work' => "#!/usr/bin/env ruby\nrequire_relative '../lib/job'\nJob.private_class_method(:perform)\n"
    }

    with_project(files: files) do |root|
      report = Necropsy.analyze(root: root)
      expect(report.findings.map { |finding| finding.node.symbol_id }).not_to include('Job.private_class_method', 'Job.helper')
    end
  end

  it 'keeps conditional visibility changes within the possible class receivers' do
    source = <<~RUBY
      class First
        def self.work; end
      end
      class Second
        def self.work; end
      end
      class Other
        def self.work; end
      end
      class Caller
        def self.run(flag)
          klass = flag ? First : Second
          klass.private_class_method :work
        end
      end
    RUBY

    with_project(files: { 'app/branches.rb' => source }) do |root|
      graph = graph_for_scan(scan_project(root))
      %w[First.work Second.work].each do |name|
        expect(graph.matching_blockers(name)).to include(have_attributes(kind: :visibility_activation))
      end
      expect(graph.matching_blockers('Other.work')).to be_empty
    end
  end

  it 'keeps cross-file visibility changes conservative when load order is unknown' do
    files = {
      'lib/a_modifier.rb' => "class VisibilityOrder\n  private :work\nend\n",
      'lib/z_definition.rb' => "class VisibilityOrder\n  def work; end\nend\n"
    }

    with_project(files: files) do |root|
      scan = scan_project(root)
      work = definitions(scan, 'VisibilityOrder#work').fetch(0)

      expect(work.visibility).to eq(:public)
      expect(scan.semantic_blockers).to include(
        have_attributes(kind: :visibility_activation, scope_kind: :message, scope_value: 'work')
      )
    end
  end

  it 'updates newly scanned definitions and retains cross-file visibility blockers' do
    files = {
      'lib/a_definition.rb' => <<~RUBY,
        class VisibilityOrder
          def self.work = :earlier
          def self.earlier_only; end
          private_class_method :earlier_only
        end
      RUBY
      'lib/b_modifier.rb' => <<~RUBY
        class VisibilityOrder
          def self.work = :local; def self.work = :local
          private_class_method :work, :work
          public_class_method :earlier_only
          private attr_accessor :first, "second"
        end
      RUBY
    }

    with_project(files: files) do |root|
      scan = scan_project(root)

      expect(definitions(scan, 'VisibilityOrder.work').map(&:visibility)).to eq(%i[public public private])
      expect(definitions(scan, 'VisibilityOrder.earlier_only').first.visibility).to eq(:private)
      expect(scan.nodes.select { |node| node.defined_via == :attr_accessor }.map { |node| [node.name, node.visibility] }).to eq(
        [['first', :private], ['first=', :private], ['second', :private], ['second=', :private]]
      )
      expect(scan.semantic_blockers.select { |blocker| blocker.kind == :visibility_activation }).to contain_exactly(
        have_attributes(scope_kind: :message, scope_value: 'work', metadata: include('file' => 'lib/b_modifier.rb', 'line' => 3)),
        have_attributes(scope_kind: :message, scope_value: 'earlier_only', metadata: include('file' => 'lib/b_modifier.rb', 'line' => 4))
      )
    end
  end

  it 'keeps a stable source digest and separate identities for grouped declarations' do
    source = <<~RUBY
      module Tools
        def first = lookup
        def second = store
        module_function :first, :second
        attr_accessor :name, :path
      end
    RUBY
    with_project(files: { 'lib/tools.rb' => source }) do |root|
      scan = scan_project(root)
      copies = scan.nodes.select { |node| node.defined_via == :module_function }
      accessors = scan.nodes.select { |node| node.defined_via == :attr_accessor }
      expect(copies.map(&:body_digest).uniq).to contain_exactly(be_frozen)
      expect(accessors.map(&:body_digest).uniq).to contain_exactly(be_frozen)
      expect(copies.first.body_digest).not_to eq(accessors.first.body_digest)
      expect((copies + accessors).map(&:graph_id).uniq.length).to eq(6)
      expect(copies.map { |copy| scan.call_sites.filter_map { |site| site.message if site.caller_id == copy.graph_id } }).to eq(
        [%w[lookup], %w[store]]
      )
    end
  end

  it 'copies calls from every reopened definition for an explicit module function' do
    files = {
      'lib/a.rb' => "module Tools\n  def work\n    from_a\n  end\nend\n",
      'lib/b.rb' => "module Tools\n  def work\n    from_b\n  end\nend\n",
      'lib/c.rb' => "module Tools\n  module_function :work\nend\n"
    }

    with_project(files: files) do |root|
      scan = scan_project(root)
      instances = definitions(scan, 'Tools#work')
      module_copy = definitions(scan, 'Tools.work').fetch(0)
      copied_calls = scan.call_sites.select { |site| site.caller_id == module_copy.graph_id }

      expect(copied_calls.map(&:message)).to contain_exactly('from_a', 'from_b')
      expect(instances.map(&:visibility)).to contain_exactly(:public, :public)
    end
  end

  it 'copies grouped module functions in declaration order, with the matching visibility and signature' do
    source = <<~RUBY
      module Tools
        def one = first
        def two(value) = second(value)
        def one = third
        module_function :two, :one
        def two(value) = fourth(value)
      end
    RUBY
    with_project(files: { 'lib/tools.rb' => source }) do |root|
      scan = scan_project(root)
      copies = scan.nodes.select { |node| node.defined_via == :module_function }
      calls = scan.call_sites.select { |site| site.metadata['module_function'] }
      expect(copies.map(&:name)).to eq(%w[two one])
      expect(calls.map(&:message)).to eq(%w[second fourth first third])
      expect(copies.map { |copy| scan.method_signatures.fetch(copy.graph_id).fetch('minimum_positionals') }).to eq([1, 0])
      expect(definitions(scan, 'Tools#one').map(&:visibility)).to eq(%i[public private])
      expect(definitions(scan, 'Tools#two').map(&:visibility)).to eq(%i[private public])
    end
  end

  it 'resolves an explicit module function declared before reopened definitions' do
    files = {
      'lib/a_macro.rb' => "module Tools\n  module_function :work\nend\n",
      'lib/b.rb' => "module Tools\n  def work\n    from_b\n  end\nend\n",
      'lib/c.rb' => "module Tools\n  def work\n    from_c\n  end\nend\n"
    }

    with_project(files: files) do |root|
      scan = scan_project(root)
      module_copy = definitions(scan, 'Tools.work').fetch(0)
      copied_calls = scan.call_sites.select { |site| site.caller_id == module_copy.graph_id }

      expect(copied_calls.map(&:message)).to contain_exactly('from_b', 'from_c')
    end
  end

  it 'keeps implicit module-function copies associated with their syntactic definitions' do
    files = {
      'lib/a.rb' => "module Tools\n  module_function\n  def work\n    from_a\n  end\nend\n",
      'lib/b.rb' => "module Tools\n  module_function\n  def work\n    from_b\n  end\nend\n"
    }

    with_project(files: files) do |root|
      scan = scan_project(root)
      copies = definitions(scan, 'Tools.work').to_h { |definition| [definition.file, definition] }

      expect(scan.call_sites.select { |site| site.caller_id == copies.fetch('lib/a.rb').graph_id }.map(&:message))
        .to contain_exactly('from_a')
      expect(scan.call_sites.select { |site| site.caller_id == copies.fetch('lib/b.rb').graph_id }.map(&:message))
        .to contain_exactly('from_b')
    end
  end

  it 'copies string-named and symbol-named module functions without changing the following definition mode' do
    source = <<~RUBY
      module Tools
        def work = helper
        def helper = :done
        module_function "work", :helper
        def another = work
        module_function "another"
        def later = :other
      end
      Tools.another
    RUBY
    with_project(files: { 'bin/tools.rb' => source }) do |root|
      scan = scan_project(root)
      expect(scan.nodes.select { |node| node.defined_via == :module_function }.map(&:symbol_id)).to eq(
        %w[Tools.work Tools.helper Tools.another]
      )
      expect(definitions(scan, 'Tools#work').first.visibility).to eq(:private)
      expect(definitions(scan, 'Tools#later').first.visibility).to eq(:public)
      copied_calls = scan.call_sites.select { |site| site.metadata['module_function'] }
      expect(copied_calls.map(&:message)).to eq(%w[helper work])
      expect(Necropsy::GraphSelfCheck.new(Necropsy.analyze(root: root)).validate!).to be(true)
    end
  end

  it 'keeps a dynamic module_function argument separate from the no-argument mode' do
    source = <<~RUBY
      module Tools
        def work; end
        module_function choose_name
        def later; end
      end
    RUBY
    with_project(files: { 'lib/tools.rb' => source }) do |root|
      scan = scan_project(root)
      expect(definitions(scan, 'Tools.later')).to be_empty
      expect(definitions(scan, 'Tools#later').first.visibility).to eq(:public)
      expect(scan.semantic_blockers).to include(have_attributes(kind: :visibility_activation, scope_value: 'Tools'))
      expect(scan.call_sites.map(&:message)).to eq(['choose_name'])
    end
  end

  it 'keeps literal and unresolved removal names on the receiver that owns the table' do
    source = <<~RUBY
      class Store
        def old; end
        def another; end
        def self.build; end
        remove_method "old", :another, choose_name
      end
      Store.singleton_class.undef_method "build"
    RUBY
    with_project(files: { 'lib/store.rb' => source }) do |root|
      blockers = scan_project(root).semantic_blockers
      expect(blockers).to include(
        have_attributes(kind: :remove_method, scope_value: 'old'),
        have_attributes(kind: :remove_method, scope_value: 'another'),
        have_attributes(kind: :dynamic_method_removal, scope_kind: :global),
        have_attributes(kind: :undef_method, scope_value: 'build', metadata: include('owner_scope' => ['Store']))
      )
    end
  end

  it 'protects removal targets on a method table passed as a parameter' do
    source = <<~RUBY
      class Store
        def old; end
        def self.build; end
        def unused; end
        def self.drop(table)
          table.remove_method(:old)
          table.singleton_class.undef_method("build")
        end
      end
      Store.drop(Store)
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      report = Necropsy.analyze(root: root)
      expect(report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }).to eq(
        'Store#old' => :blocked, 'Store.build' => :blocked, 'Store#unused' => :unreachable
      )
    end
  end

  it 'visits the block of a custom remover on an unresolved receiver' do
    source = <<~RUBY
      class Registry
        def remove_method(name) = yield
        def process(table) = table.remove_method(:legacy) { helper }
        def helper = :ok
      end
      Registry.new.process(Registry.new)
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      expect(Necropsy.analyze(root: root).findings).to be_empty
    end
  end

  it 'records unresolved removal names even when the method table is unknown' do
    with_project(files: { 'lib/drop.rb' => 'class Store; def drop(table, name) = table.remove_method(name); end' }) do |root|
      result = scan_project(root)
      expect(result.semantic_blockers).to include(have_attributes(kind: :dynamic_method_removal, scope_kind: :global))
      expect(result.call_sites.map(&:message)).to eq(['remove_method'])
    end
  end

  it 'keeps definition ids stable across comments and line shifts' do
    original = "class Shifted\n  def call\n    helper\n  end\nend\n"
    shifted = "# leading comment\n\nclass Shifted\n  # method comment\n  def call\n    helper\n  end\nend\n"

    with_project(files: { 'lib/shifted.rb' => original }) do |root|
      first_scan = scan_in_order(root, ['lib/shifted.rb'])
      first = definitions(first_scan, 'Shifted#call').fetch(0)
      first_site = first_scan.call_sites.find { |site| site.message == 'helper' }
      write_project_file(root, 'lib/shifted.rb', shifted)
      second_scan = scan_in_order(root, ['lib/shifted.rb'])
      second = definitions(second_scan, 'Shifted#call').fetch(0)
      second_site = second_scan.call_sites.find { |site| site.message == 'helper' }

      expect(second.line).not_to eq(first.line)
      expect(second).to have_attributes(body_digest: first.body_digest, definition_id: first.definition_id)
      expect(second_site.line).not_to eq(first_site.line)
      expect(second_site).to have_attributes(
        call_site_id: first_site.call_site_id,
        caller_definition_id: first_site.caller_definition_id
      )
    end
  end

  it 'keeps a file root id path-stable while retaining its changing content digest' do
    with_project(files: { 'lib/load_unit.rb' => "VALUE = 1\n" }) do |root|
      first = definitions(scan_in_order(root, ['lib/load_unit.rb']), 'file:lib/load_unit.rb').fetch(0)
      write_project_file(root, 'lib/load_unit.rb', "VALUE = 2\n")
      second = definitions(scan_in_order(root, ['lib/load_unit.rb']), 'file:lib/load_unit.rb').fetch(0)

      expect(second.definition_id).to eq(first.definition_id)
      expect(second.body_digest).not_to eq(first.body_digest)
    end
  end

  it 'is deterministic across input order and cache round trips' do
    files = {
      'lib/a.rb' => "class Ordered\n  def call\n    from_a\n  end\nend\n",
      'lib/b.rb' => "class Ordered\n  def call\n    from_b\n  end\nend\n"
    }

    with_project(files: files) do |root|
      forward = scan_in_order(root, files.keys)
      reverse = scan_in_order(root, files.keys.reverse)
      cached_first = scan_project(root)
      cached_second = project_for(root).scan_result

      expect(reverse.nodes.map(&:to_h)).to eq(forward.nodes.map(&:to_h))
      expect(reverse.call_sites.map(&:to_h)).to eq(forward.call_sites.map(&:to_h))
      expect(forward.call_sites).to all(satisfy { |site| site.call_site_id.start_with?('call:v1:') })
      expect(cached_second.nodes.map(&:to_h)).to eq(cached_first.nodes.map(&:to_h))
      expect(cached_second.call_sites.map(&:to_h)).to eq(cached_first.call_sites.map(&:to_h))
    end
  end
end
