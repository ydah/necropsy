# frozen_string_literal: true

RSpec.describe 'Ruby define_method receivers' do
  def analyze(source)
    with_project(files: { 'bin/run.rb' => source }, config: { cache: { enabled: false } }) { |root| Necropsy.analyze(root: root) }
  end

  it 'dispatches the target table hook and visits the new body under its own caller' do
    source = <<~RUBY
      Events = []
      class Target
        def self.method_added(name) = Events << name
        def self.singleton_method_added(name) = Events << name
        private def prepare = :ready
      end
      AliasTarget = Target
      AliasTarget.define_method(:direct) { prepare }
      module Installer
        private
        table = AliasTarget
        table.define_method(:local) { prepare }
        operation = :define_method
        table.send(operation, :reflected) { prepare }
        table.singleton_class.__send__(:define_method, :on_class) { :ready }
      end
      [Events, Target.new.direct, Target.new.local, Target.new.reflected, Target.on_class]
    RUBY
    expect(Module.new.module_eval(source)).to eq([%i[singleton_method_added prepare direct local reflected on_class], *Array.new(4, :ready)])

    report = analyze(source)
    graph = report.graph
    %w[Target#direct Target#local Target#reflected Target.on_class].each do |name|
      expect(graph.nodes.fetch(name)).to have_attributes(defined_via: :define_method, visibility: :public)
    end
    expect(graph.method_nodes.map(&:symbol_id).grep(/Installer/)).to be_empty
    expect(report.findings.map { |finding| finding.node.symbol_id }).to be_empty
    expect(graph.call_sites.select { |site| site.message == 'prepare' }.map(&:caller_id)).to contain_exactly(
      graph.nodes.fetch('Target#direct').graph_id, graph.nodes.fetch('Target#local').graph_id, graph.nodes.fetch('Target#reflected').graph_id
    )
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'uses class-body visibility and module-function state on the matching receiver' do
    source = <<~RUBY
      module Feature
        module_function
        self.define_method(:first) { :first }
        Feature.public_send(:define_method, :second) { :second }
      end
      class Host
        class << self
          private
          Host.singleton_class.define_method(:hidden) { :hidden }
          Host.define_method(:exposed) { :exposed }
        end
      end
      [Feature.first, Feature.second, Host.send(:hidden), Host.new.exposed]
    RUBY
    expect(Module.new.module_eval(source)).to eq(%i[first second hidden exposed])

    definitions = analyze(source).graph.nodes
    expect(definitions.fetch('Feature#first').visibility).to eq(:private)
    expect(definitions.fetch('Feature#second').visibility).to eq(:private)
    expect(definitions.fetch('Feature.first').visibility).to eq(:public)
    expect(definitions.fetch('Feature.second').visibility).to eq(:public)
    expect(definitions.fetch('Host.hidden').visibility).to eq(:private)
    expect(definitions.fetch('Host#exposed').visibility).to eq(:public)
  end

  it 'does not add methods to a lexical owner for overrides or unresolved receivers' do
    source = <<~RUBY
      class Target
        def self.define_method(name, &body) = name
      end
      class Installer
        Target.define_method(:ignored) { :ignored }
        def install(target)
          target.define_method(:later) { prepare }
        end
        def prepare = :ready
      end
    RUBY
    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Target.instance_methods(false)).to be_empty

    report = analyze(source)
    expect(report.graph.method_nodes.map(&:symbol_id)).to contain_exactly('Target.define_method', 'Installer#install', 'Installer#prepare')
    expect(report.graph.call_sites).to include(have_attributes(message: 'define_method', receiver_name: 'Target'))
    root_id = report.graph.nodes.fetch('Installer#install').graph_id
    expect(report.graph.call_sites).not_to include(have_attributes(message: 'prepare', caller_id: root_id))
  end

  it 'keeps inherited and reflected overrides as ordinary calls' do
    source = <<~RUBY
      Events = []
      class Parent
        def self.define_method(name, &) = Events << name
      end
      class Child < Parent; end
      class Interceptor
        def self.send(message, name, &) = Events << [message, name]
      end
      Child.define_method(:inherited_override) { :ignored }
      Interceptor.send(:define_method, :reflective_override) { :ignored }
      Events
    RUBY
    expect(Module.new.module_eval(source)).to eq([:inherited_override, %i[define_method reflective_override]])

    report = analyze(source)
    expect(report.graph.method_nodes.map(&:symbol_id)).to contain_exactly('Parent.define_method', 'Interceptor.send')
    expect(report.findings).to be_empty
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'records hooks and deferred method bodies under their respective callers' do
    source = <<~RUBY
      class Target
        def helper = :ready
        def self.method_added(name) = name
      end
      class Installer
        def self.register
          Target.define_method(:deferred) { helper }
        end
        def self.unknown(name)
          Target.define_method(name) { helper }
        end
      end
    RUBY
    report = analyze(source)
    graph = report.graph
    expect(graph.call_sites.select { |site| site.message == 'method_added' }.map(&:caller_id)).to contain_exactly(
      graph.nodes.fetch('Installer.register').graph_id, graph.nodes.fetch('Installer.unknown').graph_id
    )
    expect(graph.call_sites.select { |site| site.message == 'helper' }.map(&:caller_id))
      .to include(graph.nodes.fetch('Target#deferred').graph_id)
    expect(report.findings.map { |finding| finding.node.symbol_id }).to include('Target.method_added', 'Target#helper')
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'ignores a literal block when a separate callable supplies the method body' do
    source = <<~RUBY
      class Target
        def self.ignored = raise('unexpected block invocation')
      end
      Target.define_method(:registered, -> { :ready }) { Target.ignored }
      Target.new.registered
    RUBY
    expect(Module.new.module_eval(source)).to eq(:ready)

    report = analyze(source)
    expect(report.graph.call_sites).not_to include(have_attributes(message: 'ignored'))
    expect(report.findings).to include(have_attributes(node: have_attributes(symbol_id: 'Target.ignored'), classification: :unreachable))
  end

  it 'looks up callbacks on subclasses when a class method installs methods on self' do
    source = <<~RUBY
      class Parent
        def self.install = define_method(:run) { :done }
      end
      class Child < Parent
        def self.method_added(name) = register(name)
        private_class_method def self.register(name) = name
      end
      Child.install
      Child.new.run
    RUBY
    expect(Module.new.module_eval(source)).to eq(:done)
    report = analyze(source)
    expect(report.findings).to be_empty
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'keeps hook dispatch for implicit and self-receiver calls in class methods' do
    source = <<~RUBY
      Events = []
      class Target
        def self.method_added(name) = record(name)
        def self.record(name) = Events << name
        def self.install
          define_method(:implicit) { :ready }
          self.define_method(:explicit_self) { :ready }
        end
      end
      Target.install
      [Events, Target.new.implicit, Target.new.explicit_self]
    RUBY
    expect(Module.new.module_eval(source)).to eq([%i[implicit explicit_self], :ready, :ready])

    report = analyze(source)
    expect(report.findings).to be_empty
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end
end
