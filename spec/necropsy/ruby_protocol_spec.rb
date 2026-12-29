# frozen_string_literal: true

RSpec.describe 'Ruby protocol dispatch' do
  def analyze(source, test: nil)
    files = { 'bin/main.rb' => source }
    files['spec/run_spec.rb'] = test if test
    with_project(files: files) do |root|
      Necropsy.analyze(root: root).tap { |report| expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true) }
    end
  end

  def protocol_sites(report, name)
    report.graph.call_sites.select { |site| site.message == name && site.metadata['derived_via'] == 'rta_implicit' }
  end

  def runtime_methods(report)
    report.graph.method_nodes.select { |node| report.reachability.runtime_paths.key?(node.graph_id) }.map(&:symbol_id)
  end

  it 'follows each via inherited Enumerable operations, including implicit self and blockless predicates' do
    report = analyze(<<~RUBY)
      module App
        class Base
          include Enumerable
          private def each = yield(1)
        end
        class Items < Base
          def summary = [sum, any?, all?, one?, none?, filter_map(&:to_s)]
        end
      end
      items = App::Items.new
      items.summary
      items.map { |item| item * 2 }
      items.find_index(1)
    RUBY

    expect(runtime_methods(report)).to include('App::Base#each')
    expect(protocol_sites(report, 'each').map { |site| site.metadata['implicit_from'] })
      .to match_array(%w[sum any? all? one? none? filter_map map find_index])
  end

  it 'resolves extensions on a class and an included module without allocating the class' do
    report = analyze(<<~RUBY)
      module Iteration
        include Enumerable
        def each = yield(1)
      end
      class Items
        extend Iteration
      end
      class Jobs
        extend Enumerable
        def self.each = yield(1)
      end
      Items.to_a
      Jobs.first
    RUBY

    expect(runtime_methods(report)).to include('Iteration#each', 'Jobs.each')
  end

  it 'only iterates the receiver types that use the core implementation' do
    report = analyze(<<~RUBY)
      class Items
        include Enumerable
        def each = yield(1)
      end
      class Other
        include Enumerable
        def each = yield(2)
        def map = []
      end
      list = rand < 0.5 ? Items.new : Other.new
      list.map { |item| item * 2 }
    RUBY

    expect(runtime_methods(report)).to include('Items#each', 'Other#map')
    expect(runtime_methods(report)).not_to include('Other#each')
  end

  it 'keeps blockless enumerators, reflection, overrides and lexically shadowed modules out of protocol dispatch' do
    report = analyze(<<~RUBY)
      class Items
        include Enumerable
        def each = yield(1)
        def sum = 1
      end
      module Local
        module Enumerable
          def to_a = []
        end
        class Values
          include Enumerable
          def each = yield(2)
        end
      end
      items = Items.new
      items.map
      items.select(&nil)
      items.chunk { |value| value }
      items.find_index
      items.sum
      items.respond_to?(:count)
      Local::Values.new.to_a
    RUBY

    expect(protocol_sites(report, 'each')).to be_empty
    expect(runtime_methods(report)).not_to include('Items#each', 'Local::Values#each')
  end

  it 'dispatches Comparable operators to the receiver comparator with one argument' do
    report = analyze(<<~RUBY)
      module Order
        include Comparable
        def <=>(other) = 1
      end
      class Value
        include Order
      end
      a = Value.new
      b = Value.new
      [a < b, a >= b, a == b, a.between?(a, b), a.clamp(a, b)]
    RUBY

    comparisons = protocol_sites(report, '<=>')
    expect(comparisons.map { |site| site.metadata['implicit_from'] }).to match_array(%w[< >= == between? clamp])
    expect(comparisons.map { |site| site.metadata.dig('arguments', 'positional_count') }).to all(eq(1))
    expect(runtime_methods(report)).to include('Order#<=>')
  end

  it 'does not infer comparison or iteration from matching names alone' do
    report = analyze(<<~RUBY)
      class Value
        include Comparable
        def <=>(other) = 1
        def >(other) = true
        def each = yield(1)
        def map = []
      end
      item = Value.new
      item > item
      item.map(&:to_s)
    RUBY

    expect(protocol_sites(report, '<=>')).to be_empty
    expect(protocol_sites(report, 'each')).to be_empty
  end

  it 'keeps protocol calls from tests in the test domain' do
    report = analyze(<<~RUBY, test: 'Items.new.count')
      class Items
        include Enumerable
        def each = yield(1)
      end
    RUBY

    expect(report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] })
      .to include('Items#each' => :test_only_reachable)
  end

  it 'does not use an unrelated each to iterate a built-in container' do
    report = analyze(<<~RUBY)
      class Unrelated
        def each = yield(1)
      end
      Unrelated.new
      [1, 2].map(&:to_s)
      { key: 1 }.select { |key, value| value }
      Array.new.map(&:to_s)
    RUBY

    expect(protocol_sites(report, 'each').map(&:receiver_name)).to contain_exactly('Array', 'Hash', 'Array')
    expect(report.findings.select(&:actionable?).map { |f| f.node.symbol_id }).to include('Unrelated#each')
  end

  it 'follows a protocol reached by super on the original receiver' do
    report = analyze(<<~RUBY)
      class Items
        include Enumerable
        def each = yield(1)
        def map(&) = super
      end
      Items.new.map(&:to_s)
    RUBY

    expect(runtime_methods(report)).to include('Items#each')
  end

  it 'uses the test protocol only on the test path of a shared caller' do
    report = analyze(<<~RUBY, test: 'Items.include Enumerable; App.run')
      class Items
        def each = yield(1)
      end
      class App
        def self.run
          items = Items.new
          items.to_a if items.respond_to?(:to_a)
        end
      end
      App.run
    RUBY

    expect(report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] })
      .to include('Items#each' => :test_only_reachable)
  end

  it 'keeps protocol helpers when the receiver handles other messages dynamically' do
    report = analyze(<<~RUBY)
      class Items
        include Enumerable
        def method_missing(*) = nil
        def each = yield(1)
      end
      Items.new.to_a
    RUBY

    expect(runtime_methods(report)).to include('Items#each')
  end
end
