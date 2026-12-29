# frozen_string_literal: true

RSpec.describe 'named class and module factories' do
  def analyze(source, test: nil, lib: nil)
    files = { 'bin/run.rb' => source }
    files['spec/run_spec.rb'] = test if test
    files['lib/job.rb'] = lib if lib
    with_project(files: files) do |root|
      Necropsy.analyze(root: root).tap { |report| expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true) }
    end
  end

  def reached(report, paths = report.reachability.runtime_paths)
    report.graph.method_nodes.select { |node| paths.key?(node.graph_id) }.map(&:symbol_id)
  end

  def candidates(report)
    report.actionable_candidates.map { |finding| finding.node.symbol_id }
  end

  it 'follows an inherited enumerator and initializer through a named subclass without a body' do
    report = analyze(<<~RUBY)
      class Bag
        def self.inherited(child) = child
        def initialize = nil
        def rows = yield(7)
        def unused = nil
      end
      Other = Class.new(Bag)
      Other.new.enum_for(:rows).next
    RUBY
    expect(report.graph.class_info('Other')).to have_attributes(kind: :class, superclass: 'Bag')
    expect(reached(report)).to contain_exactly('Bag#initialize', 'Bag#rows', 'Bag.inherited')
    expect(report.graph.call_sites.count { |site| site.message == 'inherited' }).to eq(1)
    expect(candidates(report)).to include('Bag#unused')
  end

  it 'assigns the block methods to the new class and keeps visibility local' do
    report = analyze(<<~RUBY)
      module Factory
        Job = Class.new do
          def self.call = new.run
          def run = helper
          private
          def helper = :done
          def unused = nil
        end
        def outside = nil
      end
      Factory::Job.call
    RUBY
    expect(report.graph.class_info('Factory::Job')).to have_attributes(kind: :class, superclass: 'Object')
    expect(reached(report)).to contain_exactly('Factory::Job.call', 'Factory::Job#run', 'Factory::Job#helper')
    methods = report.graph.method_nodes.to_h { |node| [node.symbol_id, node.visibility] }
    expect(methods).to include('Factory::Job#helper' => :private, 'Factory#outside' => :public)
    expect(candidates(report)).to include('Factory::Job#unused')
  end

  it 'uses the lexical scope for the superclass and block constants of a qualified assignment' do
    report = analyze(<<~RUBY)
      module Registry
        class Helper; def self.call = :wrong; end
      end
      module App
        class Helper; def self.call = :right; end
        class Base; def run = :base; end
        Parent = Base
        ::Registry::Job = ::Class.new(Parent) do
          def run = [super, Helper.call]
        end
      end
      class Registry::Job
        class Helper; def self.call = :wrong; end
      end
      Registry::Job.new.run
    RUBY
    expect(report.graph.class_info('Registry::Job').superclass).to eq('App::Base')
    expect(reached(report)).to contain_exactly('Registry::Job#run', 'App::Base#run', 'App::Helper.call')
  end

  it 'uses the new module as the owner of mixin methods and inclusion hooks' do
    report = analyze(<<~RUBY)
      module Registry; end
      Registry::Feature = Module.new do
        def self.included(host) = host
        def run = :done
      end
      Host = Class.new do
        include Registry::Feature
      end
      Host.new.run
    RUBY
    expect(report.graph.class_info('Registry::Feature').kind).to eq(:module)
    expect(report.graph.class_info('Host').includes).to eq(['Registry::Feature'])
    expect(reached(report)).to contain_exactly('Registry::Feature.included', 'Registry::Feature#run')
  end

  it 'keeps a test subclass and its inherited calls in the test domain' do
    report = analyze('class Parent; def run = :done; end', test: <<~RUBY)
      Fake = Class.new(Parent) do
        def run = super
      end
      Fake.new.run
    RUBY
    expect(reached(report)).to be_empty
    expect(reached(report, report.reachability.test_paths)).to contain_exactly('Fake#run', 'Parent#run')
  end

  it 'marks an unresolved superclass dynamic instead of substituting Object' do
    report = analyze('Job = Class.new(load_parent) { def run = :done }; Job.new.run')
    expect(report.graph.class_info('Job')).to have_attributes(dynamic: true, superclass: nil)
    expect(reached(report)).to include('Job#run')
  end

  it 'does not assume a single superclass from a reassigned parent alias' do
    report = analyze(<<~RUBY)
      class A; def run = 1; def self.inherited(child) = child; end
      class B; def run = 2; def self.inherited(child) = child; end
      Parent = A
      Parent = B
      Job = Class.new(Parent)
      Job.new.run
    RUBY
    expect(report.graph.class_info('Job')).to have_attributes(dynamic: true, superclass: nil)
    expect(candidates(report)).not_to include('A#run', 'B#run', 'A.inherited', 'B.inherited')
    expect(reached(report)).not_to include('A.inherited', 'B.inherited')
  end

  it 'does not treat reassigned or conditional constants as exact named factories' do
    report = analyze(<<~RUBY)
      class Base; end
      Replaced = Class.new(Base)
      Replaced = Object
      Conditional = Class.new(Base) if ENV['USE_BASE']
    RUBY
    expect(report.graph.class_info('Replaced')).to be_nil
    expect(report.graph.class_info('Conditional')).to be_nil
  end

  it 'distinguishes an absolute Class from a shadowing constant' do
    report = analyze(<<~RUBY)
      module App
        class Class; def self.new(parent) = parent; end
        class Base; end
        Shadow = Class.new(Base)
        Real = ::Class.new(Base)
      end
    RUBY
    expect(report.graph.class_info('App::Shadow')).to be_nil
    expect(report.graph.class_info('App::Real').superclass).to eq('App::Base')
    expect(reached(report)).to include('App::Class.new')
  end

  it 'keeps dispatch to a replacement for Class.new without manufacturing a subclass or inherited hook' do
    report = analyze(<<~RUBY)
      class Base; def self.inherited(child) = child; end
      class Class; def self.new(parent) = parent; end
      Job = Class.new(Base)
    RUBY
    expect(report.graph.class_info('Job')).to be_nil
    expect(reached(report)).to contain_exactly('Class.new')
  end

  it 'protects inherited when a custom constructor delegates to super' do
    report = analyze(<<~RUBY)
      class Base
        def self.inherited(child) = register(child)
        def self.register(child) = child
      end
      class Class; def self.new(*) = super; end
      Job = Class.new(Base)
    RUBY

    expect(candidates(report)).not_to include('Class.new', 'Base.inherited', 'Base.register')
  end

  %w[Class Module].each do |factory|
    it "follows default values of #{factory}.new block parameters" do
      report = analyze(<<~RUBY)
        class Helper; def self.run = 7; end
        Job = #{factory}.new do |owner, value = Helper.run|
          value
        end
      RUBY

      expect(reached(report)).to include('Helper.run')
    end
  end

  it 'preserves the production superclass through a test assignment to the same constant' do
    report = analyze(<<~RUBY, test: 'Job = Class.new(Fake)')
      class Base; def run = :yes; end
      class Fake; def run = :no; end
      class Job < Base; end
      Job.new.run
    RUBY

    expect(reached(report)).to contain_exactly('Base#run')
    expect(candidates(report)).to include('Fake#run')
  end

  it 'preserves a named production factory when tests reassign the constant' do
    report = analyze(<<~RUBY, test: 'Job = Class.new(Fake)')
      class Base; def run = :yes; end
      class Fake; def run = :no; end
      Job = Class.new(Base)
      Job.new.run
    RUBY

    expect(reached(report)).to contain_exactly('Base#run')
    expect(candidates(report)).to include('Fake#run')
  end

  it 'keeps both possible implementations when a class is replaced between calls' do
    report = analyze(<<~RUBY)
      class First; def run = :a; end
      class Second; def run = :b; end
      class Job < First; end
      Job.new.run
      Job = Class.new(Second)
      Job.new.run
    RUBY

    expect(candidates(report)).not_to include('First#run', 'Second#run')
  end

  it 'keeps the original parent when the named class is reopened' do
    report = analyze(<<~RUBY)
      class Parent; def run = :a; end
      Job = Class.new(Parent)
      class Job; def call = run; end
      Job.new.call
    RUBY

    expect(reached(report)).to contain_exactly('Job#call', 'Parent#run')
  end

  it 'resolves the class body self and does not activate unrelated constructors' do
    report = analyze(<<~RUBY)
      class Other; def self.new = :unused; end
      Job = Class.new do
        def self.configure = :ok
        def self.setup = :ready
        self.configure
        setup
      end
    RUBY
    expect(reached(report)).to contain_exactly('Job.configure', 'Job.setup')
    expect(candidates(report)).to include('Other.new')
  end

  it 'allows a named module factory to provide the namespace of a later assignment' do
    report = analyze(<<~RUBY)
      Registry = Module.new
      Registry::Job = Class.new { def run = :ok }
      Registry::Job.new.run
    RUBY
    expect(reached(report)).to eq(['Registry::Job#run'])
  end

  it 'preindexes inherited constants before scanning earlier callers' do
    report = analyze('Other.new; Job::WORKER.new.run', lib: <<~RUBY)
      class Other; def run = :unused; end
      class Worker; def run = :ok; end
      class Parent; WORKER = Worker; end
      Job = Class.new(Parent)
    RUBY
    expect(reached(report)).to eq(['Worker#run'])
  end

  it 'allows self as the parent in a static class body' do
    report = analyze(<<~RUBY)
      class Parent
        def run = :ok
        Child = Class.new(self)
      end
      Parent::Child.new.run
    RUBY
    expect(report.graph.class_info('Parent::Child').superclass).to eq('Parent')
    expect(reached(report)).to eq(['Parent#run'])
  end

  it 'preserves the inherited handler when a conditional alias has several possible parents' do
    report = analyze(<<~RUBY)
      class Base; def self.inherited(child) = child; end
      class Other; def self.inherited(child) = child; end
      parent = ARGV.empty? ? Base : Other
      Job = Class.new(parent)
    RUBY
    expect(report.graph.class_info('Job')).to have_attributes(dynamic: true, superclass: nil)
    expect(reached(report)).to contain_exactly('Base.inherited', 'Other.inherited')
  end

  it 'does not infer a built-in factory when Class#new was overridden elsewhere' do
    report = analyze(<<~RUBY, lib: 'class Class; def new(parent) = parent; end')
      class Base; def self.inherited(child) = child; end
      Job = Class.new(Base)
    RUBY
    expect(report.graph.class_info('Job')).to be_nil
    expect(reached(report)).to contain_exactly('Class#new')
  end

  it 'keeps test-only replacement factories out of production' do
    report = analyze(<<~RUBY, test: 'class Class; def self.new(parent) = parent; end')
      class Base; def run = 1; end
      Job = Class.new(Base)
      Job.new.run
    RUBY
    expect(report.graph.class_info('Job').superclass).to eq('Base')
    expect(reached(report)).to include('Base#run')
  end

  it 'recognizes a factory replaced through a singleton class' do
    report = analyze(<<~RUBY)
      class << Module; def new = Object; end
      Job = Module.new
    RUBY
    expect(report.graph.class_info('Job')).to be_nil
    expect(reached(report)).to contain_exactly('Module.new')
  end

  it 'dispatches inherited to Object when Class.new has no parent argument' do
    report = analyze(<<~RUBY)
      class Object; def self.inherited(child) = child; end
      Job = Class.new
    RUBY
    expect(reached(report)).to eq(['Object.inherited'])
  end

  it 'still handles implicit construction after replacing Class#new' do
    report = analyze(<<~RUBY)
      class Class; def new(arg) = arg; end
      class Factory; def self.call = new(4); end
      Factory.call
    RUBY
    expect(reached(report)).to contain_exactly('Class#new', 'Factory.call')
  end

  [
    'Class.define_singleton_method(:new) { |parent| parent }',
    'Klass = Class; def Klass.new(parent) = parent'
  ].each do |replacement|
    it "avoids inferring a class after #{replacement}" do
      report = analyze(<<~RUBY)
        class Base; def self.inherited(child) = child; end
        #{replacement}
        Job = Class.new(Base)
      RUBY
      expect(report.graph.class_info('Job')).to be_nil
      expect(reached(report)).to eq(['Class.new'])
    end
  end

  it 'does not apply an override of a nested Class to ::Class' do
    report = analyze(<<~RUBY)
      module App
        class Class; end
        def Class.new(parent) = parent
        class Base; end
        Job = ::Class.new(Base)
      end
    RUBY
    expect(report.graph.class_info('App::Job').superclass).to eq('App::Base')
    expect(reached(report)).not_to include('App::Class.new')
  end

  it 'keeps factory mixins off the enclosing lexical module' do
    report = analyze(<<~RUBY)
      module App
        Feature = Module.new { def run = :ok }
        Job = Class.new do
          include Feature
        end
      end
      App::Job.new.run
    RUBY
    expect(report.graph.class_info('App').includes).to be_empty
    expect(report.graph.class_info('App::Job').includes).to eq(['App::Feature'])
    expect(reached(report)).to eq(['App::Feature#run'])
  end
end
