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
