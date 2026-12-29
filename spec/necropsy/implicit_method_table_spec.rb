# frozen_string_literal: true

RSpec.describe 'implicit and unknown method tables' do
  def analyze(source)
    with_project(files: { 'lib/job.rb' => source }, config: { entry_points: { extra: ['Caller.run'] } }) do |root|
      return Necropsy.analyze(root: root)
    end
  end

  def findings(report)
    report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
  end

  it 'uses the tables of subclasses for inherited checks and the lexical table in class bodies' do
    source = <<~RUBY
      module Tasks
        def included; end
      end
      class Base
        def local; end
        method_defined?(:local)
        def self.check
          [method_defined?(:perform), self.public_method_defined?(:prepare), method_defined?(:included, false),
           method_defined?(:child_local, false)]
        end
      end
      class Child < Base
        include Tasks
        def perform; downstream; end
        def prepare; end
        def local; end
        def child_local; end
        def downstream; end
      end
      class Other
        def perform; end
      end
      class Caller
        def self.run; Child.check; end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run).to eq([true, true, false, true])
    report = analyze(source)
    expect(findings(report)).to include(
      'Base#local' => :blocked, 'Child#perform' => :blocked, 'Child#prepare' => :blocked, 'Child#local' => :unreachable,
      'Child#child_local' => :blocked, 'Child#downstream' => :unreachable, 'Tasks#included' => :unreachable,
      'Other#perform' => :unreachable
    )
    expect(report.graph.call_sites.none? { |site| %w[perform prepare].include?(site.message) }).to be(true)
  end

  it 'uses the class object hosting a module method for method presence checks and unbound lookups' do
    source = <<~RUBY
      module Checks
        def check; method_defined?(:perform); end
        def lookup; self.public_instance_method(:prepare); end
      end
      class Job
        extend Checks
        def perform; end
        def prepare; end
      end
      class Child < Job
        def perform; end
        def prepare; end
      end
      class Other
        def perform; end
        def prepare; end
      end
      class Caller
        def self.run; [Child.check, Child.lookup]; end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run).to eq([true, sandbox::Child.instance_method(:prepare)])
    expect(findings(analyze(source))).to include(
      'Child#perform' => :blocked, 'Child#prepare' => :blocked, 'Other#perform' => :unreachable, 'Other#prepare' => :unreachable
    )
  end

  it 'protects unbound lookups on subclass tables while preserving visibility and owner bounds' do
    source = <<~RUBY
      class Base
        def self.lookup; [instance_method(:perform), self.public_instance_method(:prepare)]; end
      end
      class Child < Base
        private def perform; end
        def prepare; end
      end
      class Sibling < Base
        private def prepare; end
      end
      class Other
        def perform; end
      end
      class Caller
        def self.run; Child.lookup; end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run).to eq([sandbox::Child.instance_method(:perform), sandbox::Child.instance_method(:prepare)])
    expect(findings(analyze(source))).to include(
      'Child#perform' => :blocked, 'Child#prepare' => :blocked, 'Sibling#prepare' => :unreachable, 'Other#perform' => :unreachable
    )
  end

  it 'retains the fact that an aliased method table is a singleton class when the receiver is unknown' do
    source = <<~RUBY
      class Job
        def self.perform; end
        def perform; end
      end
      class Caller
        def self.run
          klass = [Job].first
          table = klass.singleton_class
          table.method_defined?(:perform, false)
        end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run).to be(true)
    expect(findings(analyze(source))).to include('Job.perform' => :blocked, 'Job#perform' => :unreachable)
  end

  it 'keeps an alias of an unknown object singleton table conservative about regular ancestors' do
    source = <<~RUBY
      class Base
        def perform; end
      end
      class Job < Base
        private def perform; end
      end
      class Caller
        def self.run
          receiver = [Job.new].first
          table = receiver.singleton_class
          table.public_method_defined?(:perform)
        end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run).to be(false)
    sandbox::Job.remove_method(:perform)
    expect(sandbox::Caller.run).to be(true)
    expect(findings(analyze(source))).to include('Job#perform' => :blocked, 'Base#perform' => :blocked)
  end

  it 'preserves singleton tables when a branch has an unknown owner' do
    source = <<~RUBY
      class First
        def self.perform; end
      end
      class Second
        def self.perform; end
      end
      class Caller
        def self.run(known)
          klass = [Second].first
          table = known ? First.singleton_class : klass.singleton_class
          table.method_defined?(:perform, false)
        end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect([sandbox::Caller.run(true), sandbox::Caller.run(false)]).to eq([true, true])
    expect(findings(analyze(source))).to include('First.perform' => :blocked, 'Second.perform' => :blocked)
  end

  it 'uses the appropriate singleton table for both ordinary instances and class objects' do
    source = <<~RUBY
      module Checks
        def check; singleton_class.method_defined?(:perform); end
      end
      class Job
        include Checks
        extend Checks
        def perform; end
        def self.perform; end
      end
      class Caller
        def self.run; [Job.check, Job.new.check]; end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run).to eq([true, true])
    expect(findings(analyze(source))).to include('Job.perform' => :blocked, 'Job#perform' => :blocked)
  end

  it 'retains the subclass lookup when a direct and implicit check share a source line' do
    source = <<~RUBY
      class Base
        def self.check; [Base.method_defined?(:perform), method_defined?(:perform)]; end
      end
      class Job < Base
        def perform; end
      end
      class Caller
        def self.run; Job.check; end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run).to eq([false, true])
    expect(findings(analyze(source))).to include('Job#perform' => :blocked)
  end
end
