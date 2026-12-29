# frozen_string_literal: true

RSpec.describe 'Ruby inheritance and mixin callbacks' do
  def analyze(files, config = nil)
    with_project(files: files, config: config) { |root| Necropsy.analyze(root: root) }
  end

  def findings(report)
    report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
  end

  ['def self.inherited(child); super; end', 'def self.inherited; end'].each do |body|
    it "keeps unrelated hook names out of the dispatch for #{body}" do
      report = analyze('bin/main.rb' => <<~RUBY)
        class Base
          #{body}
        end
        class Child < Base; end
        class Other
          def self.inherited(child) = other_helper
          def self.other_helper = :other
        end
      RUBY

      expect(findings(report)).to include('Other.inherited' => :unreachable, 'Other.other_helper' => :unreachable)
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
    end
  end

  it 'dispatches inherited on each superclass, including private hooks inherited from an ancestor' do
    files = {
      'exe/check.rb' => <<~SOURCE,
        module RuboCop
          module Cop
            class Parent < Base; end
            class Child < Parent; end
            class Child; end
          end
        end
      SOURCE
      'lib/base.rb' => <<~SOURCE
        module RuboCop
          module Cop
            class Base
              class << self
                private
                def inherited(child) = register(child)
                def register(child) = child
                def unused; end
              end
              def inherited(child); end
            end
          end
        end
        class Base
          def self.inherited(child); end
        end
      SOURCE
    }
    report = analyze(files, paths: { analyze: ['lib/**'], reference: ['**/*'] })
    graph = report.graph
    calls = graph.call_sites.select { |site| site.message == 'inherited' }
    expect(calls.map(&:receiver_name)).to contain_exactly('RuboCop::Cop::Base', 'RuboCop::Cop::Parent')
    expect(calls.map(&:caller_id).uniq).to eq([graph.nodes.fetch('file:exe/check.rb').graph_id])
    expect(report.reachability.runtime_alive).to include(
      graph.nodes.fetch('RuboCop::Cop::Base.inherited').graph_id, graph.nodes.fetch('RuboCop::Cop::Base.register').graph_id
    )
    expect(findings(report)).to eq(
      'Base.inherited' => :unreachable, 'RuboCop::Cop::Base#inherited' => :unreachable, 'RuboCop::Cop::Base.unused' => :unreachable
    )
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'dispatches both hooks for each static mixin argument, without activating unrelated hooks' do
    report = analyze(
      'bin/run.rb' => <<~SOURCE,
        class Host
          include First, Second
          prepend Second
          extend First
        end
      SOURCE
      'lib/modules.rb' => <<~SOURCE
        module First
          def self.included(host); end
          def self.append_features(host); super; end
          def self.extended(host); end
          def self.extend_object(host); super; end
          def self.prepended(host); end
          private_class_method :append_features, :extend_object
        end
        module Second
          def self.included(host); end
          def self.prepend_features(host); super; end
          def self.prepended(host); end
          def self.extended(host); end
        end
        module Other
          def self.included(host); end
        end
      SOURCE
    )
    hooks = %w[First.included First.append_features First.extended First.extend_object Second.included Second.prepend_features Second.prepended]
    expect(report.reachability.runtime_alive).to include(*hooks.map { |name| report.graph.nodes.fetch(name).graph_id })
    expect(findings(report)).to eq('First.prepended' => :unreachable, 'Second.extended' => :unreachable, 'Other.included' => :unreachable)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'keeps callbacks triggered only by tests out of runtime paths' do
    report = analyze(
      'spec/check_spec.rb' => 'class Check < Parent; include Support; end',
      'lib/parent.rb' => 'class Parent; def self.inherited(child); end; end',
      'lib/support.rb' => 'module Support; def self.included(host); end; end'
    )
    expect(findings(report)).to eq('Parent.inherited' => :test_only_reachable, 'Support.included' => :test_only_reachable)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'keeps test-only mixins in test dispatch across cache reads' do
    files = {
      'bin/run.rb' => <<~RUBY,
        module Fake
          def run = :test
          def injected = :test
          def hook = :test
        end
        class Host
          def run = real
          def real = :runtime
        end
        Host.new.run
      RUBY
      'spec/example_spec.rb' => <<~RUBY
        Host.prepend Fake
        Host.extend Fake
        Host.new.run
        Host.hook
      RUBY
    }
    with_project(files: files, config: { cache: { enabled: true } }) do |root|
      2.times do
        report = Necropsy.analyze(root: root)
        graph = report.graph
        calls = graph.call_sites.select { |site| site.message == 'run' }
        targets = calls.to_h { |site| [site.test, graph.method_lookup(site).targets.map(&:symbol_id)] }
        expect(targets).to eq(false => ['Host#run'], true => ['Fake#run'])
        expect(report.reachability.runtime_alive).to include(graph.nodes.fetch('Host#run').graph_id, graph.nodes.fetch('Host#real').graph_id)
        expect(findings(report)).to include('Fake#run' => :test_only_reachable, 'Fake#hook' => :test_only_reachable)
        expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      end
    end
  end

  it 'carries the test method table through a production caller shared by both domains' do
    files = {
      'bin/run.rb' => <<~RUBY,
        module Fake
          def hello = helper
          def helper = :fake
          def unused = :unused
        end
        class Host
          def hello = :real
        end
        class App
          def self.run = Host.new.hello
        end
        App.run
      RUBY
      'spec/example_spec.rb' => 'Host.prepend Fake; App.run'
    }
    with_project(files: files, config: { cache: { enabled: true } }) do |root|
      2.times do
        report = Necropsy.analyze(root: root)
        graph = report.graph
        real = graph.nodes.fetch('Host#hello').graph_id
        fake = graph.nodes.fetch('Fake#hello').graph_id
        expect(report.reachability.runtime_paths.keys).to include(real)
        expect(report.reachability.runtime_paths.keys).not_to include(fake)
        expect(report.reachability.test_paths.keys).to include(fake)
        expect(findings(report)).to eq(
          'Fake#hello' => :test_only_reachable, 'Fake#helper' => :test_only_reachable, 'Fake#unused' => :unreachable
        )
        path = Necropsy::Diagnostics.new(report).why('Fake#hello')['path']
        expect(path&.last&.dig('edge', 'evidences')).to include(include('metadata' => include('test' => true)))
        expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      end
    end
  end

  it 'preserves both test paths when the same caller runs before and after prepend' do
    report = analyze(
      'lib/app.rb' => <<~RUBY,
        module Fake
          def hello = :fake
        end
        class Host
          def hello = real
          def real = :real
        end
        class App
          def self.run = Host.new.hello
        end
      RUBY
      'spec/app_spec.rb' => 'App.run; Host.prepend Fake; App.run'
    )
    expect(findings(report)).to include(
      'Host#hello' => :test_only_reachable, 'Host#real' => :test_only_reachable, 'Fake#hello' => :test_only_reachable
    )
  end

  it 'follows test mixins that intercept implicit calls and missing messages in shared code' do
    report = analyze(
      'bin/run.rb' => <<~RUBY,
        module Fake
          def to_s = "fake"
          def method_missing(*) = :handled
        end
        class Host
          def to_s = "production"
        end
        class App
          def self.run
            puts Host.new
            Host.new.other
          end
        end
        App.run if ENV["DEMO"]
      RUBY
      'spec/app_spec.rb' => 'Host.prepend Fake; App.run'
    )
    expect(findings(report)).to include('Fake#to_s' => :test_only_reachable, 'Fake#method_missing' => :test_only_reachable)
    edges = report.graph.incoming_edges('Fake#method_missing')
    expect(edges.flat_map(&:evidences).map { |evidence| evidence.metadata['message'] }.uniq).to eq(['other'])
  end

  it 'does not treat the built-in initializer as missing after a test prepend' do
    report = analyze(
      'lib/app.rb' => 'module Fake; def method_missing(*) = :unused; end; class Host; end; class App; def self.run = Host.new; end',
      'spec/app_spec.rb' => 'Host.prepend Fake; App.run'
    )
    expect(findings(report)).to include('Fake#method_missing' => :unreachable)
  end

  it 'follows test-only includes and extensions through a caller with no production roots' do
    report = analyze(
      'lib/app.rb' => <<~RUBY,
        module Utility
          def value = :mixed_in
        end
        module Features
          include Utility
          def build = :extended
        end
        class Host; end
        class App
          def self.run = [Host.new.value, Host.build]
        end
      RUBY
      'spec/app_spec.rb' => 'Host.include Features; Host.extend Features; App.run'
    )
    expect(findings(report)).to include('Utility#value' => :test_only_reachable, 'Features#build' => :test_only_reachable)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'keeps a test override and its super call on the test path' do
    report = analyze(
      'bin/run.rb' => <<~RUBY,
        module Instrumentation
          def run = super
        end
        class Host
          def run = :real
        end
        class App
          def self.run = Host.new.run
        end
        App.run
      RUBY
      'spec/app_spec.rb' => 'Host.prepend Instrumentation; App.run'
    )
    graph = report.graph
    real = graph.nodes.fetch('Host#run').graph_id
    fake = graph.nodes.fetch('Instrumentation#run').graph_id
    expect(graph.edges_from(fake, domain: :test)).to have_key(real)
    expect(report.reachability.runtime_paths[real]).to eq(graph.nodes.fetch('App.run').graph_id)
    expect(findings(report)).to eq('Instrumentation#run' => :test_only_reachable)
  end

  %w[name_resolution cha rta].each do |analyzer|
    it "resolves a test mixin using #{analyzer} even when the same target exists on a subclass" do
      files = {
        'lib/app.rb' => <<~RUBY,
          module Fake
            def hello = help
            def help = :actual
          end
          class Host; end
          class Child < Host
            include Fake
          end
          class App
            def self.run = Host.new.hello
          end
        RUBY
        'spec/app_spec.rb' => 'Host.include Fake; App.run'
      }
      report = analyze(files, { analyzers: { static: [analyzer] } })
      expect(findings(report)).to include('Fake#help' => :test_only_reachable)
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
    end
  end

  it 'checks test-only RTA targets after narrowing by instantiated classes' do
    files = {
      'lib/app.rb' => <<~RUBY,
        module Fake
          def hello = help
          def help = :actual
        end
        class Host; end
        class App
          def self.run(obj = Host.new) = obj.hello
        end
      RUBY
      'spec/app_spec.rb' => 'Host.include Fake; App.run'
    }
    report = analyze(files, { analyzers: { static: ['rta'] } })
    expect(findings(report)).to include('Fake#help' => :test_only_reachable)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)

    files['lib/alternatives.rb'] = 4.times.map { |i| "class Option#{i}; def hello = #{i}; end" }.join("\n")
    report = analyze(files)
    expect(findings(report)).to include('Fake#help' => :test_only_reachable)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'does not add unresolved test sites when static analyzers are disabled' do
    files = {
      'lib/app.rb' => 'module Fake; def method_missing(*) = :actual; end; class Host; end; class App; def self.run = Host.new.unknown; end',
      'spec/app_spec.rb' => 'Host.prepend Fake; App.run'
    }
    report = analyze(files, { analyzers: { static: [] } })
    expect(report.graph.call_sites.map { |site| site.metadata['derived_via'] }).not_to include('test_mixin')
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'does not duplicate unrelated production calls with the same selector' do
    report = analyze(
      'bin/run.rb' => 'module Fake; def call = :fake; end; class Host; end; class App; def self.call = :real; end; App.call',
      'spec/app_spec.rb' => 'Host.prepend Fake'
    )
    expect(report.graph.call_sites.count { |site| site.message == 'call' }).to eq(1)
    expect(findings(report)).to eq('Fake#call' => :unreachable)
  end

  it 'uses lexical constant aliases before unrelated top-level names' do
    report = analyze(
      'bin/run.rb' => 'module App; Parent = Actual; Feature = Support; class Job < Parent; include Feature; end; class Child < Job; end; end',
      'lib/hooks.rb' => <<~SOURCE
        class Actual; def self.inherited(child); end; end
        class Parent; def self.inherited(child); end; end
        module Support; def self.included(host); end; end
        module Feature; def self.included(host); end; end
      SOURCE
    )
    expect(findings(report)).to eq('Parent.inherited' => :unreachable, 'Feature.included' => :unreachable)
  end

  it 'recognizes singleton hooks provided by extend without invoking ordinary instance methods' do
    report = analyze(
      'bin/run.rb' => 'class Job < Parent; include Feature; end',
      'lib/hooks.rb' => <<~SOURCE
        module Hooks
          private def inherited(child); end
          private def included(host); end
        end
        module Feature; extend Hooks; end
        class Parent; extend Hooks; end
        module Unused; def included(host); end; end
      SOURCE
    )
    expect(findings(report)).to eq('Unused#included' => :unreachable)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'omits sites when the named receivers have no matching singleton hooks' do
    report = analyze(
      'bin/run.rb' => 'class Child < Parent; include Feature; extend Other; end',
      'lib/parent.rb' => 'class Parent; def inherited(child); end; end',
      'lib/modules.rb' => 'module Feature; def included(host); end; end; module Other; def self.included(host); end; end'
    )
    expect(report.graph.call_sites.map(&:message)).to contain_exactly('include', 'extend')
    expect(findings(report)).to eq('Parent#inherited' => :unreachable, 'Feature#included' => :unreachable, 'Other.included' => :unreachable)
  end

  it 'does not invoke built-in mixin hooks through a locally overridden include' do
    report = analyze(
      'bin/run.rb' => 'class Host; def self.include(feature); end; include Feature; end; Host.include Feature',
      'lib/modules.rb' => 'module Feature; def self.included(host); end; end'
    )
    expect(findings(report)).to eq('Feature.included' => :unreachable)
  end

  it 'follows mixin overrides that delegate to Ruby and attaches explicit relations to the receiver' do
    report = analyze('bin/run.rb' => <<~RUBY)
      module First
        def self.included(host); end
        def first = :first
      end
      module Second
        def self.extended(host); end
        def second = :second
      end
      class Host
        def self.include(mod) = super
        self.include First
      end
      class Installer
        Host.extend(Second)
      end
      Host.new.first
      Host.second
    RUBY
    host = report.graph.class_info('Host')
    expect(host.includes).to eq(['First'])
    expect(host.singleton_includes).to eq(['Second'])
    expect(report.graph.class_info('Installer').dynamic).to be(false)
    expect(report.findings).to be_empty
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'does not manufacture inherited calls from a local replacement for Class.new' do
    report = analyze('bin/run.rb' => <<~RUBY)
      class Parent; def self.inherited(child); end; end
      class Class; def self.new(parent) = parent; end
      Class.new(Parent)
    RUBY
    expect(findings(report)).to eq('Parent.inherited' => :unreachable)
  end

  it 'uses the caller receiver of Class.new(self), including inherited factories' do
    report = analyze('bin/run.rb' => <<~RUBY)
      class Parent
        def self.inherited(child) = register
        def self.register = :done
        def self.factory = Class.new(self)
      end
      class Child < Parent
        def self.inherited(child) = remember
        def self.remember = :done
      end
      Parent.factory
      Child.factory
      class Unrelated; def self.inherited(child); end; end
    RUBY
    graph = report.graph
    calls = graph.call_sites.select { |site| site.message == 'inherited' }
    expect(calls.map(&:caller_id)).to include(graph.nodes.fetch('Parent.factory').graph_id)
    expect(findings(report)).to eq('Unrelated.inherited' => :unreachable)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'keeps self in a factory separate from unrelated inheritance hooks' do
    report = analyze('bin/run.rb' => <<~RUBY)
      class Other; def self.inherited(child); end; end
      class Factory; def self.build = Class.new(self); end
      Factory.build
    RUBY
    expect(findings(report)).to eq('Other.inherited' => :unreachable)
  end

  it 'keeps instance extend separate from an override on the class and follows explicit super arguments' do
    report = analyze('bin/run.rb' => <<~RUBY)
      module Feature
        def self.extended(host) = helper
        def self.included(host) = helper
        def self.helper = :registered
      end
      class Host
        def self.extend(mod); end
        def install = extend(Feature)
        def self.include(*mods) = super(Feature)
        include
      end
      Host.new.install
    RUBY
    expect(findings(report)).to eq('Host.extend' => :unreachable)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  %w[include prepend extend].each do |macro|
    it "uses explicit super arguments when an overridden #{macro} is invoked" do
      receiver = macro == 'extend' ? 'Host' : 'Host.new'
      source = <<~RUBY
        module Feature
          def run = helper
          def helper = :used
        end
        module Ignored
          def run = :unused
        end
        class Host
          def self.#{macro}(*mods) = super(Feature)
          #{macro} Ignored
        end
        class Inactive
          def self.#{macro}(*mods) = super(Feature)
        end
        #{receiver}.run
      RUBY
      expect(Module.new.module_eval(source)).to eq(:used)
      report = analyze('bin/run.rb' => source)
      key = { 'include' => :includes, 'prepend' => :prepends, 'extend' => :singleton_includes }.fetch(macro)
      expect(report.graph.class_info('Host').public_send(key)).to eq(['Feature'])
      expect(report.graph.class_info('Inactive').public_send(key)).to be_empty
      expect(findings(report)).to eq('Ignored#run' => :unreachable, "Inactive.#{macro}" => :unreachable)
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
    end
  end

  it 'keeps conditional super mixins out of the static lookup order' do
    report = analyze('bin/run.rb' => <<~RUBY)
      module Layer
        def compute = :optional
      end
      class Worker
        def self.prepend(enabled)
          super(Layer) if enabled
        end
        prepend false
        def compute = :used
      end
      Worker.new.compute
    RUBY
    expect(report.graph.class_info('Worker').prepends).to be_empty
    expect(report.graph.blockers).to include(have_attributes(kind: :dynamic_ancestry, scope_value: contain_exactly('Worker', 'Layer')))
    expect(findings(report)['Worker#compute']).not_to eq(:unreachable)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'keeps conditional forwarding super out of the static lookup order' do
    report = analyze('bin/run.rb' => <<~RUBY)
      module Layer; def compute = :optional; end
      class Worker
        def self.include(*mods)
          super if ENV['WITH_LAYER']
        end
        include Layer
      end
    RUBY
    expect(report.graph.class_info('Worker').includes).to be_empty
    expect(report.graph.blockers).to include(have_attributes(kind: :dynamic_ancestry, scope_value: contain_exactly('Worker', 'Layer')))
  end

  it 'resolves qualified ancestry through namespace aliases for instance and singleton super calls' do
    report = analyze('bin/run.rb' => <<~RUBY)
      module NS
        class Parent
          def run = :ok
          def self.open = :ok
        end
        module Feature
          def add = :ok
        end
      end
      AliasNS = NS
      class Child < AliasNS::Parent
        include AliasNS::Feature
        def run = super
        def self.open = super
        def add = super
      end
      Child.new.run
      Child.new.add
      Child.open
    RUBY
    expect(report.graph.class_info('Child')).to have_attributes(superclass: 'NS::Parent', includes: ['NS::Feature'])
    expect(report.findings).to be_empty
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'dispatches inherited for Class.new and parenthesized superclasses at the caller' do
    report = analyze('bin/run.rb' => <<~RUBY)
      class Parent
        def self.inherited(child) = register(child)
        def self.register(child) = child
      end
      class Factory
        def self.build
          parent = Parent
          Class.new(parent)
        end
      end
      Factory.build
      class Named < (Parent); end
      ::Class.new(Parent)
    RUBY
    graph = report.graph
    calls = graph.call_sites.select { |site| site.message == 'inherited' }
    expect(calls.map { |site| [graph.nodes.fetch(site.caller_id).symbol_id, site.line] }).to contain_exactly(
      ['Factory.build', 8], ['file:bin/run.rb', 12], ['file:bin/run.rb', 13]
    )
    expect(report.findings).to be_empty
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'does not treat a namespaced Class constant as Ruby Class' do
    report = analyze('bin/run.rb' => <<~RUBY)
      class Parent; def self.inherited(child); end; end
      module App
        class Class; def self.new(parent) = parent; end
        Class.new(Parent)
      end
    RUBY
    expect(findings(report)).to eq('Parent.inherited' => :unreachable)
  end

  it 'ties explicit and conditional mixin hooks to the invoking method or file' do
    report = analyze('bin/run.rb' => <<~RUBY)
      module Feature
        def self.included(host) = register(host)
        def self.prepended(host) = register(host)
        def self.extended(host) = register(host)
        def self.register(host) = host
      end
      class Host
        def self.install
          mixin = Feature
          include mixin
        end
        def self.unused
          extend Feature
        end
      end
      Host.install
      Host.prepend(Feature) if enabled?
      Object.new.extend(Feature)
      include Feature
    RUBY

    graph = report.graph
    calls = graph.call_sites.select { |site| %w[included extended prepended].include?(site.message) }
    expect(calls.map { |site| [graph.nodes.fetch(site.caller_id).symbol_id, site.message] }).to contain_exactly(
      %w[Host.install included], %w[Host.unused extended], %w[file:bin/run.rb prepended],
      %w[file:bin/run.rb extended], %w[file:bin/run.rb included]
    )
    expect(findings(report)).to eq('Host.unused' => :unreachable)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end
end
