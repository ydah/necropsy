# frozen_string_literal: true

RSpec.describe 'Enumerable result consumption' do
  def analyze(source, test: nil)
    project_source = <<~RUBY
      class Bag
        include Enumerable
        def each = yield(4)
      end
      #{source}
    RUBY

    files = { 'bin/main.rb' => project_source }
    files['spec/run_spec.rb'] = test if test
    with_project(files: files) do |root|
      Necropsy.analyze(root: root).tap { |report| expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true) }
    end
  end

  def iterations(report)
    report.graph.call_sites.select { |site| site.message == 'each' && site.metadata['derived_via'] == 'rta_implicit' }
  end

  [
    'values = ARGV.empty? ? Bag.new.map : []; values.first',
    'values = ARGV.empty? ? Bag.new.map : []; [*values]',
    'values = ARGV.empty? ? Bag.new.map : []; for value in values; value; end',
    'values = ARGV.empty? ? Bag.new.map : []; values.with_index.first',
    'values = []; values = Bag.new.map if ARGV.empty?; values.first',
    'values = ARGV.empty? ? Bag.new.map : []; consume(values)',
    'def self.values = ARGV.empty? ? Bag.new.map : []; values.first',
    '1.times { values = Bag.new.map; values.first }',
    '1.times { values = Bag.new.map; [*values] }'
  ].each do |expression|
    it "retains a possible source for #{expression}" do
      report = analyze(expression)
      expect(report.findings.select(&:actionable?).map { |item| item.node.symbol_id }).not_to include('Bag#each')
    end
  end

  [
    'values = ARGV.empty? ? Bag.new.map : []; values.with_index',
    'values = ARGV.empty? ? Bag.new.map : []; values = [1]; values.first',
    '1.times { values = Bag.new.map; values = [1]; values.first }',
    '1.times { values = Bag.new.map }; 2.times { values = [1]; values.first }'
  ].each do |expression|
    it "keeps an unused source eligible for #{expression}" do
      report = analyze(expression)
      expect(report.findings.select(&:actionable?).map { |item| item.node.symbol_id }).to include('Bag#each')
    end
  end

  {
    'Bag.new.map.to_a' => %w[map to_a none],
    'Bag.new.map.take(1)' => %w[map take none],
    'Bag.new.map.find_index(4)' => %w[map find_index none],
    'Bag.new.map(&nil).entries' => %w[map entries nil],
    'Bag.new.select.each { |value| value > 1 }' => %w[select each none],
    'iterator = Bag.new.map; iterator.next' => %w[map next none],
    'iterator = Bag.new.find_index; saved = iterator; iterator = nil; saved.peek' => %w[find_index peek none]
  }.each do |source, (producer, consumer, block_kind)|
    it "activates the original each for #{source}" do
      report = analyze(source)
      sites = report.graph.call_sites
      origin = sites.find { |site| site.message == producer }
      use = sites.find { |site| site.message == consumer && !site.metadata['derived_via'] }

      expect(origin.metadata.fetch('block_kind')).to eq(block_kind)
      expect(use.metadata['receiver_call_site_id']).to eq(origin.call_site_id)
      expect(iterations(report).map { |site| site.metadata['derived_from_call_site_id'] }).to eq([origin.call_site_id])
      expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Bag#each').graph_id)
    end
  end

  it 'does not activate a discarded, unconsumed or replaced result' do
    report = analyze(<<~RUBY)
      Bag.new.map
      Bag.new.map(&nil).size
      Bag.new.map.take(0)
      Bag.new.map.first(0)
      Bag.new.map.find_index
      Bag.new.map.with_index
      Bag.new.map.select
      Bag.new.select.each
      Bag.new.map.each(&nil)
      iterator = Bag.new.find_index
      iterator = (1..3).to_enum
      iterator.next
    RUBY

    expect(iterations(report)).to be_empty
    expect(report.reachability.runtime_paths).not_to have_key(report.graph.nodes.fetch('Bag#each').graph_id)
  end

  it 'resolves the outer each on the enumerator without activating another allocated class' do
    report = analyze(<<~RUBY)
      class Other
        def each = yield(0)
      end
      Other.new
      Bag.new.select.each { |value| value > 1 }
    RUBY

    expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Bag#each').graph_id)
    expect(report.reachability.runtime_paths).not_to have_key(report.graph.nodes.fetch('Other#each').graph_id)
    expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id }).to include('Other#each')
  end

  it 'keeps ordinary dispatch when a replacement operation returns another iterable' do
    report = analyze(<<~RUBY)
      class Other
        def each = yield(0)
      end
      class Bag
        def select = Other.new
      end
      Bag.new.select.each { |value| value }
    RUBY

    expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Other#each').graph_id)
  end

  it 'keeps an inherited reader open to replacement results from subclasses' do
    report = analyze(<<~RUBY)
      class Other
        def each = work
        def work = :used
      end
      class Bag
        def run = map.each { |value| value }
      end
      class Child < Bag
        def map = Other.new
      end
      Child.new.run
    RUBY

    expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id }).not_to include('Other#each', 'Other#work')
  end

  it 'rechecks the reader when only its producer is overridden in a test' do
    report = analyze(<<~RUBY, test: 'module Fake; def map = Other.new; end; Bag.prepend Fake; App.run')
      class Other
        def each = work
        def work = :used
      end
      class App
        def self.run = Bag.new.map.each { |value| value }
      end
      App.run
    RUBY

    expect(report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] })
      .to include('Other#each' => :test_only_reachable, 'Other#work' => :test_only_reachable)
  end

  it 'tracks a sequence of deferred reads until a terminal operation starts iteration' do
    report = analyze('iterator = Bag.new.map.with_index; iterator.select.to_a')

    expect(iterations(report).map { |site| site.metadata['implicit_from'] }).to eq(['map'])
    expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Bag#each').graph_id)
  end

  [
    'Bag.new.lazy.map { |i| i }.force',
    'Bag.new.map.lazy.select { |i| true }.first',
    'e = Bag.new.lazy.grep(Integer); alias_e = e.drop(1); alias_e.to_a',
    'Bag.new.lazy.eager.map { |i| i }',
    'Bag.new.lazy.zip([1]) { |pair| pair }',
    'Bag.new.lazy.each_with_index.map { |v, i| v }.first',
    'Bag.new.lazy.to_enum.take(1).force',
    'Bag.new.slice_when { |a, b| a < b }.first',
    'Bag.new.chunk { |i| i }.to_a',
    'Bag.new.chain([1]).first'
  ].each do |expression|
    it "starts the original iterator once for #{expression}" do
      report = analyze(expression)

      expect(iterations(report).size).to eq(1)
      expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Bag#each').graph_id)
    end
  end

  it 'keeps lazy transformations dormant until there is a nonempty read' do
    report = analyze(<<~RUBY)
      Bag.new.lazy.map { |i| i }
      Bag.new.map.lazy.take(1)
      Bag.new.lazy.take(0).force
      Bag.new.lazy.zip([1])
      Bag.new.lazy.with_index { |v, i| i }
      Bag.new.chunk_while { |a, b| a < b }
      Bag.new.slice_before(1)
      Bag.new.chain([1])
    RUBY

    expect(iterations(report)).to be_empty
    expect(report.reachability.runtime_paths).not_to have_key(report.graph.nodes.fetch('Bag#each').graph_id)
  end

  it 'preserves an override that returns a different object from lazy' do
    report = analyze(<<~RUBY)
      class Other
        def force = 1
      end
      class Bag
        def lazy = Other.new
      end
      Bag.new.lazy.force
    RUBY

    runtime = report.reachability.runtime_paths
    expect(runtime).to have_key(report.graph.nodes.fetch('Other#force').graph_id)
    expect(runtime).not_to have_key(report.graph.nodes.fetch('Bag#each').graph_id)
  end

  it 'resolves shared enumerator prefixes once even when the last reader is looked up first' do
    count = 40
    report = analyze("e = Bag.new;#{'e = e.map;' * count}e.first")
    graph = report.graph
    readers = graph.call_sites.select { |site| site.metadata['receiver_call_site_id'] }
    dispatch = Necropsy::Graph::RubyDispatch.new(graph)

    expect(readers.size).to eq(count)
    expect(graph).to receive(:unique_call_site).at_most(count).times.and_call_original
    expect(readers.reverse.map { |site| dispatch.method_lookup(site).reason }.uniq).to eq(['core_enumerator'])
    expect(report.reachability.runtime_paths).to have_key(graph.nodes.fetch('Bag#each').graph_id)
  end

  it 'keeps a local iterator when the value analysis runs out of steps before its reader' do
    report = analyze("e = Bag.new;#{'e = e.map;' * 200}e.first")

    expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id }).not_to include('Bag#each')
    expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Bag#each').graph_id)
  end

  it 'links direct calls outside the value analysis budget without consuming discarded iterators' do
    report = analyze("#{'a = 1;' * 300}Bag.new.map; Bag.new.select.first")

    expect(iterations(report).map { |site| site.metadata['implicit_from'] }).to eq(['select'])
  end

  it 'follows direct and captured iterators inside blocks without matching shadowed names' do
    report = analyze(<<~RUBY)
      saved = Bag.new.map
      unused = Bag.new.find_all
      1.times { Bag.new.reject.first }
      1.times { saved.next }
      [[1]].each { |unused| unused.first }
    RUBY

    expect(iterations(report).map { |site| site.metadata['implicit_from'] }).to contain_exactly('map', 'reject')
  end

  it 'keeps the later value of a local captured by a deferred block' do
    report = analyze(<<~RUBY)
      class Other
        def first = work
        def work = 1
      end
      iterator = Bag.new.map
      task = -> { iterator.first }
      iterator = Other.new
      task.call
    RUBY

    expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id })
      .not_to include('Other#first', 'Other#work')
  end

  %w[extend singleton_class.include singleton_class.prepend].each do |change|
    it "keeps reader overrides added via #{change} on an iterator alias" do
      report = analyze(<<~RUBY)
        module Custom
          def first = work
          def work = 1
        end
        iterator = Bag.new.map
        copy = iterator
        copy.#{change}(Custom)
        iterator.first
      RUBY

      expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id })
        .not_to include('Custom#first', 'Custom#work')
    end
  end

  it 'keeps the reader on a reopened Enumerable and its helpers' do
    report = analyze(<<~RUBY)
      module Enumerable
        def first = work
        def work = 42
      end
      Bag.new.select.first
    RUBY

    expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Enumerable#first').graph_id)
    expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Enumerable#work').graph_id)
  end

  {
    'a return value' => 'def self.take = Bag.new.map; take.first',
    'a returned alias' => 'def self.take; saved = Bag.new.map; return saved; end; take.peek',
    'an argument' => 'def self.take(e) = e.next; take(Bag.new.map)',
    'an argument alias' => 'def self.take(e) = e.first; saved = Bag.new.map; take(saved)',
    'a chain passed to another method' => 'def self.take(e) = e.next; take(Bag.new.map.with_index)',
    'a stored value' => 'def self.save; @e = Bag.new.map; nil; end; save; @e.first'
  }.each do |label, source|
    it "keeps the original iterator when #{label} may be consumed outside its scope" do
      report = analyze(source)

      expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id }).not_to include('Bag#each')
      expect(iterations(report).map { |site| site.metadata['implicit_from'] }).to eq(['map'])
    end
  end

  it 'keeps an extension introduced by another method through an iterator argument' do
    report = analyze(<<~RUBY)
      module Reader
        def first = work
        def work = 1
      end
      def self.prepare(target) = target.extend(Reader)
      iterator = Bag.new.map
      prepare(iterator)
      iterator.first
    RUBY

    expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id })
      .not_to include('Reader#first', 'Reader#work')
  end

  it 'keeps an unreturned and unused local iterator unconsumed' do
    report = analyze('def self.run; e = Bag.new.map; nil; end; run')

    expect(iterations(report)).to be_empty
  end

  it 'protects escaped receivers and their private helpers without claiming they ran' do
    report = analyze(<<~RUBY)
      class Secret
        include Enumerable
        private def each = yield(work)
        private def work = 1
      end
      class Builder
        def self.iterator = Secret.new.map
      end
      Builder.iterator
    RUBY

    expect(report.reachability.runtime_paths).not_to have_key(report.graph.nodes.fetch('Secret#each').graph_id)
    expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id })
      .not_to include('Secret#each', 'Secret#work')
    expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id }).to include('Bag#each')
  end

  it 'binds a module function reader to the producer in the same copied body' do
    report = analyze(<<~RUBY)
      class Other
        def each = yield(0)
      end
      Other.new
      module Tool
        module_function
        def run = Bag.new.map.each { |i| i }
      end
      Tool.run
    RUBY

    readers = report.graph.call_sites.select { |site| site.metadata['receiver_call_site_id'] }
    expect(readers.size).to eq(2)
    readers.each do |reader|
      expect(report.graph.unique_call_site(reader.metadata['receiver_call_site_id']).caller_id).to eq(reader.caller_id)
    end
    expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Bag#each').graph_id)
    expect(report.reachability.runtime_paths).not_to have_key(report.graph.nodes.fetch('Other#each').graph_id)
  end

  it 'does not conflate separate producer calls or activate an overridden map' do
    report = analyze(<<~RUBY)
      class Other
        include Enumerable
        def each = yield(7)
        def map = [1, 2]
      end
      first = Bag.new.map
      Bag.new.map
      Other.new.map.to_a
      first.next
    RUBY

    sources = report.graph.call_sites.select { |site| site.message == 'map' }
    expect(iterations(report).map { |site| site.metadata['derived_from_call_site_id'] }).to eq([sources.first.call_site_id])
    expect(report.reachability.runtime_paths).not_to have_key(report.graph.nodes.fetch('Other#each').graph_id)
  end

  it 'does not route native array slices through a reopened each' do
    report = analyze(<<~RUBY)
      class Array
        def each = yield(1)
      end
      [1].first
      [1].first(1)
      [1].take(1)
      [1].drop(1)
      Bag.new.first
    RUBY
    expect(iterations(report).map(&:receiver_name)).to eq(['Bag'])
    expect(report.findings.map { |finding| finding.node.symbol_id }).to contain_exactly('Array#each')
  end

  it 'retains each when a slice implementation dispatches it explicitly' do
    report = analyze(<<~RUBY)
      class Array
        def each = yield(1)
        def first = each { |v| return v }
      end
      [1].first
    RUBY
    expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Array#each').graph_id)
  end
end
