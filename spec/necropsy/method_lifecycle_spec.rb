# frozen_string_literal: true

RSpec.describe 'Ruby method lifecycle callbacks' do
  def analyze(files)
    with_project(files: files) { |root| Necropsy.analyze(root: root) }
  end

  def findings(report)
    report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
  end

  def callbacks(report)
    report.graph.call_sites.select { |site| site.metadata['implicit_private_dispatch'] && site.message.match?(/method_(added|removed|undefined)\z/) }
  end

  ['def item.run = 1', 'item.define_singleton_method(:run) { 1 }', 'item.install'].each do |operation|
    it "calls the object's singleton hook for #{operation}" do
      source = <<~RUBY
        Events = []
        module Recorder
          private def singleton_method_added(name) = register(name)
          private def register(name) = Events << name
        end
        class Host
          include Recorder
          def install = define_singleton_method(:run) { 1 }
        end
        class Other
          def singleton_method_added(name) = :unrelated
        end
        item = Host.new
        #{operation}
        Events
      RUBY
      expect(Module.new.module_eval(source)).to eq([:run])
      report = analyze('bin/run.rb' => source)
      expect(findings(report).keys).not_to include('Recorder#singleton_method_added', 'Recorder#register')
      expect(findings(report)).to include('Other#singleton_method_added' => :unreachable)
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
    end
  end

  it 'respects when the receiver acquires a hook on its instances' do
    report = analyze('bin/run.rb' => <<~RUBY)
      class Host; end
      item = Host.new
      def item.before = 1
      class Host
        def singleton_method_added(name) = name
      end
      def item.after = 2
    RUBY
    expect(callbacks(report).map { |site| [site.receiver_kind, site.receiver_name, site.line] }).to eq([[:instance, 'Host', 7]])
  end

  it 'protects a possible subclass callback when the installer is inherited' do
    report = analyze('bin/run.rb' => <<~RUBY)
      class Parent
        def install = define_singleton_method(:run) { 1 }
      end
      class Child < Parent
        def singleton_method_added(name) = register(name)
        private def register(name) = name
      end
      Child.new.install
    RUBY
    expect(findings(report)).to include('Child#singleton_method_added' => :blocked, 'Child#register' => :blocked)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'dispatches the class hook for a local alias even when the method name is unknown' do
    report = analyze('bin/run.rb' => <<~RUBY)
      class Host
        def self.singleton_method_added(name) = :hook
      end
      target = Host
      target.define_singleton_method(ARGV.first) { 1 }
    RUBY
    expect(callbacks(report).map { |site| [site.receiver_kind, site.receiver_name, site.line] }).to eq(
      [[:constant, 'Host', 2], [:constant, 'Host', 5]]
    )
  end

  it 'dispatches callbacks for Class.new and Module.new definitions' do
    source = <<~RUBY
      Events = []
      Job = Class.new do
        def self.method_added(name) = Events << name
        def self.singleton_method_added(name) = Events << name
        def run = :yes
      end
      Feature = Module.new do
        def self.method_added(name) = Events << name
        define_method(:run) { :yes }
      end
      Job.new.run
      Object.new.extend(Feature).run
      Events
    RUBY
    expect(Module.new.module_eval(source)).to eq(%i[singleton_method_added run run])

    report = analyze('bin/run.rb' => source)
    expect(report.findings).to be_empty
    expect(callbacks(report).map { |site| [site.receiver_name, site.message, site.line] }).to contain_exactly(
      ['Job', 'singleton_method_added', 4], ['Job', 'method_added', 5], ['Feature', 'method_added', 9]
    )
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'keeps hooks and private helpers only when the matching method table changes' do
    source = <<~RUBY
      Events = []
      class Parent
        class << self
          private
          def method_added(name) = record(name)
          def record(name) = Events << name
        end
      end
      class Child < Parent
        def self.setting = :no_instance_event
        attr_reader :title
        define_method(:run) { :yes }
        alias_method :start, :run
        alias go start
        def self.method_added(name) = Events << :too_late
      end
      class Last; def run = :yes; def self.method_added(name) = Events << :too_late; end
      class WrongTable
        def singleton_method_added(name) = Events << :instance_hook
        def self.run = :yes
      end
      class Unrelated
        def self.method_added(name) = Events << :unrelated
      end
      Child.new.go
      Child.setting
      Last.new.run
      WrongTable.run
      Events
    RUBY
    expect(Module.new.module_eval(source)).to eq(%i[title run start go])

    report = analyze('bin/run.rb' => source)
    expect(findings(report)).to include(
      'Child.method_added' => :unreachable, 'Last.method_added' => :unreachable,
      'WrongTable#singleton_method_added' => :unreachable, 'Unrelated.method_added' => :unreachable
    )
    expect(findings(report)).not_to have_key('Parent.method_added')
    expect(findings(report)).not_to have_key('Parent.record')
    expect(callbacks(report).map { |site| [site.receiver_name, site.message] }.uniq).to eq([%w[Child method_added]])
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'uses active singleton mixins in lookup order' do
    source = <<~RUBY
      Events = []
      module Wrapper
        private def method_added(name) = Events << name
      end
      module Hooks
        prepend Wrapper
        def method_added(name) = Events << :shadowed
      end
      class Host
        def before = :before
        extend Hooks
        def after = :after
        extend Hooks
      end
      Events
    RUBY
    expect(Module.new.module_eval(source)).to eq([:after])

    report = analyze('bin/run.rb' => source)
    expect(findings(report)).to include('Hooks#method_added' => :unreachable)
    expect(findings(report)).not_to have_key('Wrapper#method_added')
    expect(callbacks(report).map { |site| [site.receiver_name, site.message, site.line] }).to eq([['Host', 'method_added', 12]])
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'keeps callbacks that run before another file prepends a hook' do
    report = analyze(
      'bin/run.rb' => <<~RUBY,
        module Hooks
          def method_added(name) = :later
        end
        class Host
          def self.method_added(name) = register(name)
          private_class_method def self.register(name) = name
          def work = 1
        end
        require_relative '../lib/patch'
      RUBY
      'lib/patch.rb' => 'class << Host; prepend Hooks; end'
    )
    expect(findings(report).keys).not_to include('Host.method_added', 'Host.register')
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'considers a hook replaced by a required file before the next definition' do
    report = analyze(
      'bin/run.rb' => <<~RUBY,
        class Host
          def self.method_added(name) = :original
        end
        require_relative '../lib/patch'
        class Host
          def work = 1
        end
      RUBY
      'lib/patch.rb' => <<~RUBY
        class Host
          def self.method_added(name) = register(name)
          private_class_method def self.register(name) = name
        end
      RUBY
    )
    expect(findings(report)).not_to have_key('Host.register')
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'keeps the original hook when a conditional prepend may not have run' do
    report = analyze('bin/run.rb' => <<~RUBY)
      module Hooks
        def method_added(name) = :override
      end
      class Host
        def self.method_added(name) = :original
        class << self
          prepend Hooks if ENV['OVERRIDE']
        end
        def run = 1
      end
    RUBY
    expect(findings(report)).not_to have_key('Host.method_added')
    expect(findings(report)).to include('Hooks#method_added' => :blocked)
  end

  it 'uses the exact order of redefinitions on the same line' do
    report = analyze('bin/run.rb' => <<~RUBY)
      class Host; def self.method_added(name) = first; def run = :yes; def self.method_added(name) = last; end
      Host.new.run
      class Host
        def self.first = :first
        def self.last = :last
      end
    RUBY
    definitions = report.graph.definitions_for('Host.method_added')
    first, last = definitions.partition do |definition|
      report.graph.edges_from(definition.graph_id).key?(report.graph.nodes.fetch('Host.first').graph_id)
    end
    expect(first.size).to eq(1)
    expect(last.size).to eq(1)
    expect(report.reachability.runtime_paths).to have_key(first.first.graph_id)
    expect(report.reachability.runtime_paths).not_to have_key(last.first.graph_id)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'uses hooks prepended to Module only after the relation is installed' do
    report = analyze('bin/run.rb' => <<~RUBY)
      module Hooks
        def method_added(name) = record(name)
        private def record(name) = name
      end
      class Before; def early = 1; end
      class Module; prepend Hooks; end
      class After; def later = 2; end
      module Feature; def extra = 3; end
    RUBY
    expect(callbacks(report).map(&:receiver_name)).to contain_exactly('After', 'Feature')
    expect(findings(report)).not_to have_key('Hooks#method_added')
    expect(findings(report)).not_to have_key('Hooks#record')
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'dispatches removal and undefinition hooks to the class for the affected table' do
    source = <<~RUBY
      Events = []
      class Host
        def self.method_removed(name) = Events << [:removed, name]
        def self.method_undefined(name) = Events << [:undefined, name]
        def self.singleton_method_removed(name) = Events << [:singleton_removed, name]
        def self.singleton_method_undefined(name) = Events << [:singleton_undefined, name]

        def removed = :before
        def undefined = :before
        remove_method :removed
        undef undefined

        class << self
          def removed = :before
          def undefined = :before
          remove_method :removed
          undef_method :undefined
        end
      end
      Events
    RUBY
    expected = [%i[removed removed], %i[undefined undefined], %i[singleton_removed removed], %i[singleton_undefined undefined]]
    expect(Module.new.module_eval(source)).to eq(expected)

    report = analyze('bin/run.rb' => source)
    expect(callbacks(report).map(&:message)).to contain_exactly(
      'method_removed', 'method_undefined', 'singleton_method_removed', 'singleton_method_undefined'
    )
    expect(findings(report).keys).not_to include(
      'Host.method_removed', 'Host.method_undefined', 'Host.singleton_method_removed', 'Host.singleton_method_undefined'
    )
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'keeps an inherited hook when a conditional local hook may be absent' do
    source = <<~RUBY
      Events = []
      class Parent
        def self.method_added(name) = Events << name
      end
      class Child < Parent
        if ENV['NECROPSY_METHOD_HOOK_TEST']
          def self.method_added(name) = Events << :override
        end
        def run = :yes
      end
      Events
    RUBY
    report = analyze('bin/run.rb' => source)
    expect(callbacks(report).count { |site| site.message == 'method_added' && site.receiver_name == 'Child' }).to eq(2)
    expect(findings(report)).not_to have_key('Parent.method_added')
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'resolves physical alias evidence in RTA without substituting a missing target' do
    source = 'class Host; def run = :first; alias backup run; def run = :last; end; Host.new.backup'
    with_project(files: { 'bin/run.rb' => source }) do |root|
      project = project_for(root)
      scan = project.scan_result
      site = scan.call_sites.find { |candidate| candidate.metadata['physical_target_definition_id'] }
      target = site.metadata.fetch('physical_target_definition_id')
      missing = site.with(metadata: site.metadata.merge('physical_target_definition_id' => 'missing'))
      [[site, :complete, [target]], [missing, :unknown, []]].each do |candidate, status, targets|
        graph = Necropsy::CallGraph.new(scan.with(call_sites: [candidate]))
        result = Necropsy::Analyzers::Static::RTA.new.analyze(graph, project)
        expect(result.resolutions.map(&:resolution)).to contain_exactly(
          have_attributes(status: status, target_definition_ids: targets)
        )
        expect(result.edge_evidences.map(&:callee_id)).to eq(targets)
      end
    end
  end

  it 'keeps events from test files and uncalled methods off runtime paths' do
    report = analyze(
      'bin/run.rb' => <<~RUBY,
        class Host
          def self.method_added(name) = helper
          private_class_method def self.helper = :registered
        end
        class Installer
          def self.unused
            Host.class_eval { def later = :later }
          end
        end
      RUBY
      'spec/host_spec.rb' => 'class Host; def test_extra = :test; end'
    )
    expect(findings(report)).to include(
      'Host.method_added' => :test_only_reachable, 'Host.helper' => :test_only_reachable,
      'Installer.unused' => :unreachable, 'Host#later' => :unreachable
    )
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end
end
