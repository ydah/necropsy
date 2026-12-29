# frozen_string_literal: true

RSpec.describe 'dispatch after undefining a method' do
  def analyze(source, test: nil)
    files = { 'bin/run.rb' => source }
    files['spec/run_spec.rb'] = test if test
    with_project(files: files) do |root|
      Necropsy.analyze(root: root).tap { |report| expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true) }
    end
  end

  def runtime_methods(report)
    report.graph.method_nodes.select { |node| report.reachability.runtime_paths.key?(node.graph_id) }.map(&:symbol_id)
  end

  {
    'undef_method :map' => 'map',
    'undef :map' => 'map',
    'undef_method "=="' => 'self == 42',
    'undef_method :initialize' => 'nil'
  }.each do |removal, call|
    it "keeps the receiver's missing handler and helpers after #{removal}" do
      report = analyze(<<~RUBY)
        class Host
          include Enumerable
          #{removal}
          def run = #{call}
          private def method_missing(*) = work
          private def work = :active
        end
        Host.new.run
      RUBY

      expect(runtime_methods(report)).to include('Host#method_missing', 'Host#work')
    end
  end

  it 'keeps a missing hook when a subclass undefines an inherited comparator' do
    report = analyze(<<~RUBY)
      class Base
        def ==(other) = false
      end
      class Child < Base
        undef_method :==
        def method_missing(*) = helper
        def helper = true
      end
      Child.new == 1
    RUBY

    expect(runtime_methods(report)).to include('Child#method_missing', 'Child#helper')
  end

  it 'limits the alternative to the affected method table and owner' do
    report = analyze(<<~RUBY)
      class Host
        class << self
          undef_method :===
          def method_missing(*) = helper
          def helper = true
        end
        def method_missing(*) = :instance
      end
      class Other
        def self.method_missing(*) = :other
      end
      Host === 1
      Host.new === 1
      Other === 1
    RUBY

    expect(runtime_methods(report)).to include('Host.method_missing', 'Host.helper')
    expect(runtime_methods(report)).not_to include('Host#method_missing', 'Other.method_missing')
  end

  it 'uses the built-in constructor until the class undefines new' do
    report = analyze(<<~RUBY)
      class Regular
        def self.method_missing(*) = :other
      end
      class Custom
        class << self
          undef new
          def method_missing(*) = :custom
        end
      end
      Regular.new
      Custom.new
    RUBY

    expect(runtime_methods(report)).to include('Custom.method_missing')
    expect(runtime_methods(report)).not_to include('Regular.method_missing')
  end

  {
    'private_class_method :new' => 'Host.new',
    'class << self; private :new; end' => 'Child.new',
    'def self.new = 1; private_class_method :new' => 'Host.new',
    'class << self; private :===; end' => 'Host === 1'
  }.each do |change, call|
    it "keeps the singleton missing hook for #{call} with #{change}" do
      report = analyze(<<~RUBY)
        class Host
          #{change}
          def self.method_missing(*) = work
          def self.work = true
        end
        class Child < Host; end
        #{call}
      RUBY

      expect(runtime_methods(report)).to include('Host.method_missing', 'Host.work')
    end
  end

  it 'invokes missing handlers for explicit calls to nonpublic inherited and local methods' do
    report = analyze(<<~RUBY)
      class Inherited
        include Enumerable
        private :map
        def method_missing(*) = :map
      end
      class Local
        private def hidden = 1
        def method_missing(*) = :private
      end
      class Family
        protected def hidden = 1
        def method_missing(*) = :protected
      end
      Inherited.new.public_send(:map)
      Local.new.hidden
      Family.new.hidden
    RUBY

    expect(runtime_methods(report)).to include('Inherited#method_missing', 'Local#method_missing', 'Family#method_missing')
  end

  it 'honors public visibility, implicit private calls and reflective sends' do
    report = analyze(<<~RUBY)
      class Factory
        private_class_method :new
        def self.method_missing(*) = :class
      end
      class Host
        include Enumerable
        private :map
        public :==
        def run = map
        def method_missing(*) = :instance
      end
      Factory.send(:new)
      host = Host.new
      host.send(:map)
      host.run
      host == 1
    RUBY

    expect(runtime_methods(report)).not_to include('Factory.method_missing', 'Host#method_missing')
  end

  ['class << self; undef new; end', 'private_class_method :new'].each do |change|
    it "keeps possible results of method_missing after #{change}" do
      report = analyze(<<~RUBY)
        class Alternative
          def run = work
          private def work = 1
        end
        class Host
          #{change}
          def self.method_missing(*) = Alternative.new
          def method_missing(*) = nil
        end
        Host.new.run
      RUBY

      expect(runtime_methods(report)).to include('Host.method_missing', 'Alternative#run', 'Alternative#work')
    end
  end

  it 'invalidates cached lookups when undefinitions are removed and restored' do
    graph = analyze(<<~RUBY).graph
      class Host
        include Enumerable
        undef_method :map
        def method_missing(*) = :active
      end
      Host.new.map
    RUBY
    site = graph.call_sites.find { |call| call.message == 'map' }
    blocker = graph.blockers.find { |entry| entry.kind == :undef_method }

    expect(graph.method_lookup(site).targets.map(&:symbol_id)).to include('Host#method_missing')
    graph.send(:remove_blockers_matching) { |entry| entry == blocker }
    expect(graph.method_lookup(site).targets).to be_empty
    graph.add_blocker(blocker)
    expect(graph.method_lookup(site).targets.map(&:symbol_id)).to include('Host#method_missing')
  end

  it 'retains an unknown owner only for the method table and name being changed' do
    report = analyze(<<~RUBY)
      class Host
        include Enumerable
        def method_missing(*) = :changed
      end
      class Other
        def method_missing(*) = :unchanged
      end
      def self.disable(klass) = klass.undef_method(:map)
      disable(Host)
      Host.new.map
      Other.new == 1
    RUBY

    expect(runtime_methods(report)).to include('Host#method_missing')
    expect(runtime_methods(report)).not_to include('Other#method_missing')
  end

  [
    'Host.send(:undef_method, :map)',
    'Host.__send__("undef_method", "map")',
    'Host.public_send(:undef_method, :map)',
    'action = :undef_method; name = :map; Host.send(action, name)',
    'name = :map; Host.undef_method(name)',
    'Host.send(:private, :map)',
    'Host.send(:protected, :map)'
  ].each do |operation|
    it "tracks the method table changed by #{operation}" do
      report = analyze(<<~RUBY)
        module Handlers
          def method_missing(*) = work
          def work = :active
        end
        class Host
          include Enumerable
          include Handlers
        end
        #{operation}
        Host.new.map
      RUBY

      expect(runtime_methods(report)).to include('Handlers#method_missing', 'Handlers#work')
      expect(report.graph.blockers.map(&:kind)).not_to include(:dynamic_method_removal)
    end
  end

  it 'respects the singleton scope of method changes invoked by send' do
    report = analyze(<<~RUBY)
      class Host
        def self.method_missing(*) = work
        def self.work = 1
      end
      Host.send(:private_class_method, :new)
      Host.new
    RUBY

    expect(runtime_methods(report)).to include('Host.method_missing', 'Host.work')
    expect(report.graph.blockers).to include(have_attributes(kind: :visibility_activation, message: 'new'))
  end

  it 'applies a test-only undefinition to a production caller only in the test domain' do
    report = analyze(<<~RUBY, test: 'Host.undef_method :map; App.run')
      class Host
        include Enumerable
        def each = yield(1)
        def method_missing(*) = work
        def work = :active
      end
      class App
        def self.run = Host.new.map(&:to_s)
      end
      App.run
    RUBY

    expect(runtime_methods(report)).to include('Host#each')
    expect(report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] })
      .to include('Host#work' => :test_only_reachable)
  end
end
