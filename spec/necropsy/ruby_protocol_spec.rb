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

  it 'skips iteration for literal empty limits and retains drop(0) and positive counts' do
    report = analyze(<<~RUBY)
      class Bag
        include Enumerable
        def each = yield(1)
      end
      bag = Bag.new
      bag.take(0)
      bag.first(0)
      bag.send(:first, 0)
      bag.cycle(0) { |i| i }
      bag.min(0)
      bag.max(0)
      bag.min_by(0) { |i| i }
      bag.max_by(0) { |i| i }
      bag.map.take(0)
      bag.map.min_by(0).first
      bag.drop(0)
      bag.first(1)
    RUBY

    expect(protocol_sites(report, 'each').map { |site| site.metadata['implicit_from'] }).to contain_exactly('drop', 'first')
  end

  it 'does not confuse an empty result with a missing receiver on a zero-length read' do
    report = analyze(<<~RUBY)
      class Bag
        include Enumerable
        def each = yield(1)
      end
      class Other
        def first(n) = n
      end
      Other.new
      Bag.new.map.first(0)
    RUBY

    expect(runtime_methods(report)).not_to include('Other#first', 'Bag#each')
  end

  it 'passes the right number of arguments to each when resolving the protocol' do
    report = analyze(<<~RUBY)
      class NeedsOne
        include Enumerable
        def each(id) = yield(id)
      end
      NeedsOne.new.map { |i| i }
      NeedsOne.new.each_with_object([]) { |value, array| array << value }
      NeedsOne.new.to_a
    RUBY

    expect(runtime_methods(report)).not_to include('NeedsOne#each')
    expect(protocol_sites(report, 'each').map { |site| site.metadata.dig('arguments', 'positional_count') }).to eq([0, 0, 0])
  end

  {
    'to_a(1)' => 'id', 'to_h(1)' => 'id', 'entries(id: 1)' => 'id:',
    'each_with_index(1).to_a' => 'id', 'reverse_each(id: 1) { |v| v }' => 'id:',
    'send(:each_entry, id: 1) { |v| v }' => 'options'
  }.each do |operation, signature|
    it "forwards arguments from #{operation} to each" do
      report = analyze(<<~RUBY)
        class Items
          include Enumerable
          def each(#{signature}) = yield([:id, 1])
        end
        Items.new.#{operation}
      RUBY

      expect(runtime_methods(report)).to include('Items#each')
    end
  end

  it 'keeps literal Array and Hash receivers out of unrelated classes and subclasses' do
    report = analyze(<<~RUBY)
      class Other
        def each = yield(0)
        def map = :not_used
        def count = 0
      end
      class Tagged < Array
        def each = yield(0)
      end
      Other.new
      Tagged.new
      [1].each { |item| item }
      { key: 1 }.each { |key, value| value }
      [1].map.each { |item| item }
      { key: 1 }.map { |key, value| value }
      values = [1].freeze
      values.count
      copy = { key: 1 }
      copy.each { |key, value| value }
      [*values].each { |item| item }
    RUBY

    expect(runtime_methods(report)).not_to include('Other#each', 'Other#map', 'Other#count', 'Tagged#each')
    expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id })
      .to include('Other#each', 'Other#map', 'Other#count', 'Tagged#each')
  end

  it 'keeps reopened containers and their prepended implementations' do
    report = analyze(<<~RUBY)
      module Visit
        def each = yield(1)
      end
      class Array
        prepend Visit
      end
      class Hash
        def map = :custom
      end
      [1].each { |item| item }
      { key: 1 }.map
    RUBY

    expect(runtime_methods(report)).to include('Visit#each', 'Hash#map')
  end

  it 'scans calls on receivers that can be either an Array or a Hash' do
    report = analyze(<<~RUBY)
      class Array
        def tag = :array
      end
      class Hash
        def tag = :hash
      end
      items = flag ? [1] : { key: 2 }
      items.tag
    RUBY

    expect(runtime_methods(report)).to include('Array#tag', 'Hash#tag')
  end

  it 'preserves the core ancestors and per-object extensions of a literal' do
    report = analyze(<<~RUBY)
      module Enumerable
        def from_enum = 1
      end
      class Object
        def from_object = 2
      end
      module Extra
        def each = yield(3)
      end
      [1].from_enum
      { key: 2 }.from_object
      items = [3]
      items.extend(Extra)
      items.each { |item| item }
    RUBY

    expect(runtime_methods(report)).to include('Enumerable#from_enum', 'Object#from_object', 'Extra#each')
  end

  ['prepare(items)', 'Stored = items; Stored.extend(Extra)'].each do |change|
    it "keeps a literal receiver open after #{change}" do
      report = analyze(<<~RUBY)
        module Extra
          def each = yield(1)
        end
        def self.prepare(value) = value.extend(Extra)
        items = [1]
        #{change}
        items.each { |item| item }
      RUBY

      expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id }).not_to include('Extra#each')
    end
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
      class Other
        def each = yield(2)
        def to_a = []
      end
      Other.new
      Items.new.to_a
    RUBY

    expect(runtime_methods(report)).to include('Items#each')
    expect(runtime_methods(report)).not_to include('Other#each')
    expect(runtime_methods(report)).not_to include('Other#to_a')
    expect(runtime_methods(report)).not_to include('Items#method_missing')
  end

  it 'preserves both receiver sets when only one type gains a protocol in tests' do
    report = analyze(<<~RUBY, test: 'Jobs.include Enumerable; App.run(false)')
      class Items
        include Enumerable
        def each = yield(1)
      end
      class Jobs
        def each = yield(2)
      end
      class App
        def self.run(flag)
          list = flag ? Items.new : Jobs.new
          list.to_a
        end
      end
      App.run(true)
    RUBY

    expect(runtime_methods(report)).to include('Items#each')
    expect(report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] })
      .to include('Jobs#each' => :test_only_reachable)
  end

  it 'follows inherited protocols on the host of an included or prepended method' do
    report = analyze(<<~RUBY)
      module Summary
        def total = sum
      end
      module Mapping
        def map(&) = super
      end
      class Items
        include Enumerable
        include Summary
        prepend Mapping
        def each = yield(1)
      end
      Items.new.total
      Items.new.map(&:to_s)
    RUBY

    expect(protocol_sites(report, 'each').map { |site| site.metadata['implicit_from'] }).to contain_exactly('sum', 'map')
    expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id }).not_to include('Items#each')
  end

  it 'respects a replacement for a core container operation' do
    report = analyze(<<~RUBY)
      class Set
        include Enumerable
        def each = yield(1)
        def map = []
      end
      Set.new.map(&:to_s)
    RUBY

    expect(protocol_sites(report, 'each')).to be_empty
    expect(runtime_methods(report)).not_to include('Set#each')
  end

  it 'stops lookup at a built-in operation ahead of a superclass implementation' do
    report = analyze(<<~RUBY)
      class Base
        def sum = obsolete
        def obsolete = 0
      end
      class Items < Base
        include Enumerable
        def each = yield(1)
      end
      Items.new.sum
    RUBY

    expect(runtime_methods(report)).to eq(['Items#each'])
  end

  it 'does not constrain the result of a replaced container constructor to its receiver class' do
    report = analyze(<<~RUBY)
      class Set
        def self.new = Items.new
      end
      class Items
        include Enumerable
        def each = yield(1)
      end
      Set.new.map(&:to_s)
    RUBY

    expect(runtime_methods(report)).to include('Items#each')
  end
end
