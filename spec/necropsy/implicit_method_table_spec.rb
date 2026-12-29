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

  it 'dispatches eval and exec blocks on their receivers and restores the enclosing instance' do
    source = <<~RUBY
      class Caller
        def self.run = new.perform
        def perform
          [Caller.class_eval { helper }, Caller.instance_eval { self.second },
           Item.new.instance_exec { third }, helper]
        end
        def helper = :instance
        def second = :unused
        def third = :unused
        class << self
          private
          def helper = :class
          def second = :singleton
        end
      end
      class Item
        private
        def third = :item
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run).to eq(%i[class singleton item instance])
    report = analyze(source)
    expect(findings(report)).to eq('Caller#second' => :unreachable, 'Caller#third' => :unreachable)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'keeps the result of an overridden constructor uncertain inside instance_eval' do
    source = <<~RUBY
      class Factory
        def self.new = Caller.new
        def work = :unused
      end
      class Caller
        def self.run = Factory.new.instance_eval { work }
        def work = :actual
      end
    RUBY
    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run).to eq(:actual)
    expect(findings(analyze(source))['Caller#work']).not_to eq(:unreachable)
  end

  it 'uses the eval receiver in parameter defaults but the new instance in method bodies' do
    source = <<~RUBY
      class Caller
        def self.run
          Item.module_exec do |value = default|
            def read = value_from_instance
          end
          Item.new.read
        end
        def self.default = :unused
      end
      class Item
        def self.default = :initialized
        def self.value_from_instance = :unused
        def value_from_instance = :item
      end
    RUBY
    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run).to eq(:item)
    expect(findings(analyze(source))).to eq('Caller.default' => :unreachable, 'Item.value_from_instance' => :unreachable)
  end

  it 'keeps different instance and singleton tables separate through a branch' do
    source = <<~RUBY
      class First
        def perform = :first
        def self.perform = :unused
        def check = :first
        def self.check = :unused
      end
      class Second
        def perform = :unused
        def self.perform = :second
        def check = :unused
        def self.check = :second
      end
      class Caller
        def self.run(flag)
          table = flag ? First : Second.singleton_class
          [table.method_defined?(:check, false), table.instance_method(:perform).owner]
        end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run(true)).to eq([true, sandbox::First])
    expect(sandbox::Caller.run(false)).to eq([true, sandbox::Second.singleton_class])
    expect(findings(analyze(source))).to eq(
      'First#check' => :blocked, 'Second.check' => :blocked, 'First.check' => :unreachable, 'Second#check' => :unreachable,
      'First.perform' => :unreachable, 'Second#perform' => :unreachable
    )
  end

  it 'bounds dynamic unbound lookups to the possible tables across nested branches' do
    report = analyze(<<~RUBY)
      class Job
        def instance_job; end
        def self.unused; end
      end
      class Task
        def unused; end
        def self.class_task; end
      end
      class Other
        def instance_other; end
        def self.unused; end
      end
      class Caller
        def self.run(flag, other, name)
          table = flag ? Job : Task.singleton_class
          table = Other if other
          table.instance_method(name)
        end
      end
    RUBY

    expect(findings(report)).to eq(
      'Job#instance_job' => :blocked, 'Task.class_task' => :blocked, 'Other#instance_other' => :blocked,
      'Job.unused' => :unreachable, 'Task#unused' => :unreachable, 'Other.unused' => :unreachable
    )
  end

  it 'keeps singleton methods in scope when a join exceeds the value budget' do
    names = (0..Necropsy::FlowInterpreter::MAX_ATOMS).map { |index| "Worker#{index}" }
    report = analyze(<<~RUBY)
      #{names.map { |name| "class #{name}; def self.work; end; end" }.join("\n")}
      class Caller
        def self.run(index)
          table = case index
          #{names.each_with_index.map { |name, index| "when #{index} then #{name}.singleton_class" }.join("\n")}
          else Worker0.singleton_class
          end
          table.method_defined?(:work, false)
        end
      end
    RUBY

    expect(findings(report)).to eq(names.to_h { |name| ["#{name}.work", :blocked] })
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
