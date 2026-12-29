# frozen_string_literal: true

RSpec.describe 'virtual self dispatch' do
  def analyze(source, test_source: nil, static: %i[name_resolution cha])
    files = { 'lib/job.rb' => source }
    files['spec/job_spec.rb'] = test_source if test_source
    config = {
      cache: { enabled: false }, analyzers: { static: static },
      entry_points: { extra: ['Caller.run'] }
    }
    with_project(files: files, config: config) do |root|
      return Necropsy.analyze(root: root)
    end
  end

  def findings(report)
    report.findings.to_h { |finding| [finding.node.symbol_id, finding] }
  end

  {
    'inherited instance method' => [
      'class Base; def run = hook; private def hook = :base; end',
      'class Child < Base; private def hook = prepare; private def prepare = :child; end',
      'Child.new.run', 'Base#run', 'Child#hook', 'Child#prepare'
    ],
    'inherited singleton method' => [
      'class Base; def self.run = self.hook; def self.hook = :base; end',
      'class Child < Base; def self.hook = prepare; def self.prepare = :child; private_class_method :hook, :prepare; end',
      'Child.run', 'Base.run', 'Child.hook', 'Child.prepare'
    ],
    'transitively included method' => [
      'module Base; def run = hook; end; module Feature; include Base; end',
      'class Parent; include Feature; end; class Child < Parent; private def hook = prepare; private def prepare = :child; end',
      'Child.new.run', 'Base#run', 'Child#hook', 'Child#prepare'
    ],
    'prepended method' => [
      'module Base; def run = self.hook; private def hook = :base; end',
      'module Patch; private def hook = prepare; end; class Child; prepend Base; prepend Patch; private def prepare = :child; end',
      'Child.new.run', 'Base#run', 'Patch#hook', 'Child#prepare'
    ],
    'extended method' => [
      'module Base; def run = self.hook; private def hook = :base; end',
      'class Parent; extend Base; end; class Child < Parent; def self.hook = prepare; def self.prepare = :child; end',
      'Child.run', 'Base#run', 'Child.hook', 'Child.prepare'
    ]
  }.each do |scenario, (base, child, invocation, caller, hook, helper)|
    it "protects the target and helper from #{scenario}" do
      source = <<~RUBY
        #{base}
        #{child}
        class Other
          private def hook = :other
          private def prepare = :other
          def self.hook = :other
        end
        class Caller
          def self.run = #{invocation}
        end
      RUBY
      sandbox = Module.new
      sandbox.module_eval(source, __FILE__, __LINE__)
      expect(sandbox::Caller.run).to eq(:child)
      report = analyze(source)
      graph = report.graph
      results = findings(report)
      %w[Other#hook Other#prepare Other.hook].each do |symbol|
        expect(results.fetch(symbol)).to have_attributes(classification: :unreachable)
      end

      [hook, helper].each do |symbol|
        expect(results.fetch(symbol)).to have_attributes(classification: :blocked, actionability: :diagnostic)
      end
      override_id = graph.nodes.fetch(hook).graph_id
      caller_id = graph.nodes.fetch(caller).graph_id
      site = graph.call_sites.find { |call| call.caller_id == caller_id && call.message == 'hook' }
      expect(graph.method_lookup(site)).not_to be_complete
      expect(graph.edges_from(caller_id)).not_to have_key(override_id)
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
    end
  end

  it 'keeps RTA fallback within the virtual receiver scope' do
    report = analyze(<<~RUBY, static: %i[name_resolution cha rta])
      module Base
        def run = hook
      end
      class Child
        include Base
        private def hook = :child
      end
      class Other
        def self.hook = :other
      end
      class Caller
        def self.run = Child.new.run
      end
    RUBY

    expect(findings(report).fetch('Child#hook')).to have_attributes(classification: :blocked)
    expect(findings(report).fetch('Other.hook')).to have_attributes(classification: :unreachable)
  end

  it 'propagates an overridden respond_to? call without invoking the queried method' do
    report = analyze(<<~RUBY)
      class Base
        def run = respond_to?(:available)
        def respond_to?(name) = false
      end
      class Child < Base
        def respond_to?(name) = check
        def available = work
        private def check = true
        private def work = :unused
      end
      class Caller
        def self.run = Child.new.run
      end
    RUBY

    results = findings(report)
    expect(results.fetch('Child#check').classification).to eq(:blocked)
    expect(results.fetch('Child#work')).to be_actionable
  end

  it 'keeps an explicit constant and super on their own lookup paths' do
    report = analyze(<<~RUBY)
      class Base
        def self.run = Base.hook
        def self.hook = :base
      end
      class Parent < Base
        def self.hook = super
      end
      class Child < Parent
        def self.hook = :child
      end
      class Caller
        def self.run = [Child.run, Parent.hook]
      end
    RUBY

    graph = report.graph
    %w[Base.run Parent.hook].each do |caller|
      site = graph.call_sites.find { |call| call.caller_id == graph.nodes.fetch(caller).graph_id && call.message == 'hook' }
      expect(graph.method_lookup(site)).to have_attributes(status: :complete, targets: [graph.nodes.fetch('Base.hook')])
    end
    expect(findings(report).fetch('Child.hook')).to have_attributes(classification: :unreachable)
  end

  it 'preserves the call site domain for a test-only virtual dispatch' do
    test_source = 'class Base; def self.run = hook; end; end; Child.run'
    report = analyze(<<~RUBY, test_source: test_source)
      class Base
        def self.hook = :base
      end
      class Child < Base
        def self.hook = :child
      end
    RUBY

    expect(report.graph.matching_blockers('Child.hook', caller_domain: :test)).to include(
      have_attributes(kind: :partial_dispatch)
    )
    expect(report.graph.matching_blockers('Child.hook')).to be_empty
  end
end
