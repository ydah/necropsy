# frozen_string_literal: true

RSpec.describe 'Constructors selected by const_get' do
  def constructors(calls, definitions)
    files = {
      'lib/caller.rb' => "class Caller; def self.run(flag, name, receiver); #{calls}; end; end",
      'lib/jobs.rb' => definitions
    }
    with_project(files: files) do |root|
      graph = graph_for_project(root)
      graph.call_sites.select { |site| site.message == 'initialize' }.map { |site| site.metadata.fetch('receiver_candidates') }
    end
  end

  it 'follows finite names on a namespace alias through initialization and instance dispatch' do
    source = <<~RUBY
      module Jobs
        class First
          private def initialize = prepare
          private def prepare = :ready
          def run = :first
        end
        class Second
          private def initialize = :ready
          def run = :second
        end
      end
      Registry = Jobs
      class Unused
        def run = :unused
        private def initialize = :unused
      end
      class Caller
        def self.run(flag)
          name = flag ? :First : :Second
          target = Registry.const_get(name, false)
          target.new.run
        end
      end
    RUBY
    sandbox = Module.new
    sandbox.module_eval(source)
    expect([true, false].map { |flag| sandbox::Caller.run(flag) }).to eq(%i[first second])
    with_project(files: { 'lib/job.rb' => source }, config: { entry_points: { extra: ['Caller.run'] } }) do |root|
      report = Necropsy.analyze(root: root)
      expect(report.findings.map { |f| f.node.symbol_id }).to contain_exactly('Unused#run', 'Unused#initialize')
    end
  end

  it 'looks up strings from Object or a known namespace and observes inherit on every segment' do
    definitions = <<~RUBY
      module Jobs
        class Worker; end
        class Parent
          Default = Worker
        end
        class Child < Parent; end
      end
      class Custom
        def self.const_get(*) = nil
      end
    RUBY
    calls = <<~RUBY
      Jobs.const_get("Worker", false).new
      Jobs::Child.const_get(:Default).new
      Object.const_get("Jobs::Child::Default", true).new
      Jobs.const_get("::Jobs::Worker", false).new
    RUBY
    expect(constructors(calls, definitions)).to eq([['Jobs::Worker']] * 4)
    without_inheritance = <<~RUBY
      Jobs::Child.const_get(:Default, false).new
      Object.const_get("Jobs::Child::Default", false).new
    RUBY
    expect(constructors(without_inheritance, definitions)).to be_empty
  end

  it 'does not use the built-in result when an alias overrides the namespace singleton method' do
    definitions = <<~RUBY
      class Other; end
      module Jobs
        class Worker; end
      end
      Registry = Jobs
      def Registry.const_get(*) = Other
    RUBY
    expect(constructors('Jobs.const_get(:Worker).new', definitions)).to be_empty
  end

  it 'does not trust constants replaced by reflective writes in a class body or a method' do
    definitions = <<~RUBY
      class Replacement; end
      module Jobs
        class Worker; end
        class Other; end
      end
    RUBY
    lookup = 'Jobs.const_get(:Worker).new'
    changes = <<~RUBY
      module Jobs
        remove_const(:Worker)
        const_set(:Worker, Replacement)
      end
    RUBY
    expect(constructors(lookup, definitions + changes)).to be_empty
    expect(constructors("Jobs.const_set('Worker', Replacement); #{lookup}", definitions)).to be_empty
    expect(constructors("Jobs.send(:const_set, :Worker, Replacement); #{lookup}", definitions)).to be_empty
    expect(constructors("Jobs.const_set(name, Replacement); #{lookup}", definitions)).to be_empty
    expect(constructors('Jobs.const_get(:Other).new', definitions + changes)).to eq([['Jobs::Other']])
  end

  it 'does not infer the built-in result from an overridden method or a dynamic ancestor' do
    definitions = <<~RUBY
      class Worker; end
      class Other; end
      class Custom
        Job = Worker
        def self.const_get(*) = Other
      end
      class Child < Custom
        Job = Worker
      end
      module Override
        def const_get(*) = Other
      end
      class Extended
        extend Override
        Job = Worker
      end
      class Dynamic < parent()
        Job = Worker
      end
      class Defined
        Job = Worker
        define_singleton_method(method_name) { nil }
      end
    RUBY
    calls = %w[Custom Child Extended Dynamic Defined].map { |owner| "#{owner}.const_get(:Job).new" }.join("\n")
    expect(constructors(calls, definitions)).to be_empty
  end

  it 'leaves dynamic inputs, invalid paths and unresolved constants unknown' do
    calls = <<~RUBY
      Jobs.const_get(name).new
      Jobs.const_get(:Worker, flag).new
      receiver.const_get(:Worker).new
      Jobs.const_get(:"::Jobs::Worker").new
      Jobs.const_get("Worker::").new
      Jobs.const_get(flag ? :Worker : :Missing).new
      Jobs.const_get(:Worker, false, true).new
      Jobs.const_get(:ExternalAlias).new
    RUBY
    expect(constructors(calls, 'module Jobs; class Worker; end; ExternalAlias = Unknown; end')).to be_empty
  end

  it 'does not override a custom class-level lookup with the built-in one' do
    definitions = <<~RUBY
      module Override
        def const_get(*) = nil
      end
      class Class
        include Override
      end
      class Jobs
        class Worker; end
      end
    RUBY
    expect(constructors('Jobs.const_get(:Worker).new', definitions)).to be_empty
  end

  it 'accounts for reopening the receiver and changing the lookup on Class or Module' do
    definitions = <<~RUBY
      class Other; end
      module Replacement
        def const_get(*) = Other
      end
      class Jobs
        class Worker; end
      end
    RUBY
    changes = [
      'Jobs.class_eval { def self.const_get(*) = Other }',
      'Jobs.instance_eval { def const_get(*) = Other }',
      'Jobs.singleton_class.class_eval { def const_get(*) = Other }',
      'Class.include Replacement',
      'Module.prepend Replacement',
      'def install(klass); klass.define_singleton_method(:const_get) { Other }; end; install(Jobs)',
      'class Module; def lookup(*) = Other; alias const_get lookup; end'
    ]
    changes.each do |change|
      expect(constructors('Jobs.const_get(:Worker).new', definitions + change)).to be_empty, change
    end
    expect(constructors('Jobs.const_get(:Worker).new', "#{definitions}Other.class_eval { def self.const_get(*) = Other }"))
      .to eq([['Jobs::Worker']])
  end
end
