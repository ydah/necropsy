# frozen_string_literal: true

RSpec.describe 'Collection iteration arguments' do
  def analyze(source, test: nil, parameters: '')
    code = <<~RUBY
      class Bag
        include Enumerable
        def each#{parameters} = yield(4)
      end
      class Unrelated
        def each = yield(0)
      end
      Unrelated.new
      #{source}
    RUBY
    files = { 'bin/main.rb' => code }
    files['spec/run_spec.rb'] = test if test
    with_project(files: files) do |root|
      Necropsy.analyze(root: root).tap { |report| expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true) }
    end
  end

  def runtime_methods(report)
    report.graph.nodes.values.select { |node| report.reachability.runtime_paths.key?(node.graph_id) }.map(&:symbol_id)
  end

  [
    '[].chain(Bag.new).each { |value| value }',
    '[].chain(Bag.new).first',
    '1.times { [].chain(Bag.new).first }',
    '1.times { 1.times { [1].zip(Bag.new) } }',
    '[].chain([1], Bag.new).entries',
    '[].chain(Bag.new).chain([1]).lazy.force',
    '[1].zip(Bag.new)',
    '[1].lazy.zip(Bag.new).first',
    'bag = Bag.new; iterator = [].chain(bag); copy = iterator; iterator = nil; copy.first',
    'bag = Bag.new; [1].send(:zip, bag)',
    '[].chain(*[Bag.new]).first',
    '[1].zip(*[Bag.new.map])',
    '[].send(:chain, *[[], Bag.new.lazy]).first',
    'items = [Bag.new]; [1].zip(*items)',
    'items = [[], Bag.new.map]; [].chain(*items).first',
    'items = [Bag.new]; [].chain(*[*items]).first',
    '[].chain(Bag.new.map).first',
    '[1].chain(Bag.new).lazy.drop(1).first',
    '[1].chain(Bag.new.map).lazy.select { |n| n == 7 }.first',
    '[nil].chain(Bag.new).lazy.compact.first',
    '[1].chain(Bag.new.map).each_cons(2).first',
    '[1].chain(Bag.new).each_slice(2).first',
    '[1].chain(Bag.new).reverse_each.first',
    '[1].chain(Bag.new.map).chunk { |n| n }.first',
    'items = [1]; it = items.chain(Bag.new); items.clear; it.first',
    'items = []; it = items.lazy.zip(Bag.new.map); items << 1; it.first',
    'items = [1]; it = [].chain(items, Bag.new); items.clear; it.first',
    '[1].zip(Bag.new.map)'
  ].each do |expression|
    it "resolves the argument's each for #{expression}" do
      methods = runtime_methods(analyze(expression))

      expect(methods).to include('Bag#each')
      expect(methods).not_to include('Unrelated#each')
    end
  end

  [
    '[].chain(Bag.new)',
    '[].chain(Bag.new.map)',
    '[].chain(Bag.new).size',
    '[].chain(Bag.new.map).inspect',
    '[].chain(*[Bag.new.map])',
    'items = [Bag.new.map]; items.size',
    'items = [Bag.new.map]; [].chain(*items)',
    'items = [Bag.new.map]; [].chain(*items).first(0)',
    '[].chain(*[[1], Bag.new]).first',
    'items = [Bag.new]; [].zip(*items)',
    'items = [Bag.new]; items.clear; [1].zip(*items)',
    '[].chain(Bag.new).each',
    '[].chain(Bag.new).first(0)',
    '[].chain(Bag.new).next',
    '[1].chain(Bag.new).first',
    '[1].chain(Bag.new).lazy.map { |n| n * 2 }.first',
    '[1].chain(Bag.new).lazy.take(1).force',
    '[1].chain([2], Bag.new).take(2)',
    '[].chain(1, Bag.new).to_a',
    '[].chain(Bag.new).each(1) { |value| value }',
    '[].zip(Bag.new)',
    '[1].zip(1, Bag.new)',
    '[1].lazy.zip(Bag.new)',
    '[].lazy.zip(Bag.new).first'
  ].each do |expression|
    it "keeps an argument passed to #{expression} actionable" do
      report = analyze(expression)

      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Bag#each', 'Unrelated#each')
    end
  end

  it 'expands a shared chain once for decreasing first limits' do
    calls = 20.downto(1).map { |count| "it.first(#{count})" }
    graph = analyze("it = [].chain(Bag.new).lazy#{'.with_index' * 20}\n#{calls.join("\n")}").graph
    analyzer = Necropsy::Analyzers::Static::RTA.new
    allow(analyzer).to receive(:visit_collection_iteration).and_call_original

    analyzer.expanded_call_sites(graph)

    expect(analyzer).to have_received(:visit_collection_iteration).at_most(22).times
  end

  [
    'items.each(1) {}; items.each(1, 2) {} rescue nil',
    'begin; items.each(1, 2) {}; rescue ArgumentError; end; items.each(1) {}',
    'items.each(1) {}; items.each {} rescue nil',
    'items.each(1).first',
    'items.each_entry(1) {}',
    'items.to_a(1)',
    'items.entries(arg: 1)',
    'items.reverse_each(1) {}',
    'items.to_h(1) { |value| [value, value] }'
  ].each do |calls|
    it "preserves forwarded argument counts for #{calls}" do
      report = analyze(<<~RUBY, parameters: '(arg)')
        class Empty
          include Enumerable
          def each(*) = nil
        end
        items = Empty.new.chain(Bag.new)
        #{calls}
      RUBY

      expect(runtime_methods(report)).to include('Bag#each')
    end
  end

  it 'forwards arguments to the first input as well as the remaining inputs' do
    report = analyze('Bag.new.chain(Bag.new).each(1).each(2) {}', parameters: '(a, b)')
    iterations = report.graph.call_sites.select { |site| site.message == 'each' && site.metadata['implicit_from'] == 'chain' }

    expect(runtime_methods(report)).to include('Bag#each')
    expect(iterations.map { |site| site.metadata.dig('arguments', 'positional_count') }).to eq([2, 2])
  end

  it 'protects an escaped chain argument and its helpers without claiming iteration' do
    report = analyze(<<~RUBY)
      class Bag
        def each = yield(work)
        def work = 1
      end
      def self.iterator = [].chain(Bag.new)
      iterator
    RUBY

    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Bag#each', 'Bag#work')
    expect(runtime_methods(report)).not_to include('Bag#each', 'Bag#work')
  end

  [
    '[].chain(Bag.new).tap { |items| items.first }',
    '[].chain(Bag.new.map).then(&:first)',
    '[].chain(Bag.new.lazy).yield_self(&:to_a)',
    '[].chain(Bag.new.map).public_method(:first).call',
    'class Enumerator::Chain; def work = to_a; end; [].chain(Bag.new.map).work',
    'name = ENV.fetch("READ"); [].chain(Bag.new).send(name)'
  ].each do |expression|
    it "protects only the iterator input when the reader is uncertain in #{expression}" do
      report = analyze(expression)
      candidates = report.actionable_candidates.map { |finding| finding.node.symbol_id }

      expect(candidates).not_to include('Bag#each')
      expect(candidates).to include('Unrelated#each')
      expect(runtime_methods(report)).not_to include('Bag#each')
    end
  end

  it 'keeps a proven read even when the same iterator also has an unknown consumer' do
    report = analyze('items = [].chain(Bag.new); items.first; items.tap(&:to_a)')

    expect(runtime_methods(report)).to include('Bag#each')
  end

  [
    'bag = Bag.new; 1.times { [].chain(bag).first }',
    'bag = Bag.new; 1.times { copy = bag; [1].zip(copy) }',
    'bag = Bag.new; 1.times { bag.chain([1]).first }',
    'bag = Bag.new; [1].each { |n| bag.map.first }',
    'bag = Bag.new; 1.times { 1.times { for item in bag; item; end } }',
    'bag = Bag.new; 1.times { [*bag] }',
    'bag = ARGV.empty? ? Bag.new : []; [].chain(bag).first',
    'bag = ARGV.empty? ? Bag.new : []; 1.times { [1].zip(bag) }',
    'bag = ARGV.empty? ? Bag.new : []; bag.map.first',
    'bag = ARGV.empty? ? Bag.new : []; [].chain(bag.map).first',
    'bag = Bag.new; 1.times { [1].zip(bag.map) }',
    'bag = ARGV.empty? ? Bag.new : []; bag.chain([]).first',
    'bag = ARGV.empty? ? Bag.new : []; bag.zip([1])'
  ].each do |expression|
    it "retains only the possible input to #{expression}" do
      report = analyze(expression)
      candidates = report.actionable_candidates.map { |finding| finding.node.symbol_id }

      expect(candidates).not_to include('Bag#each')
      expect(candidates).to include('Unrelated#each')
    end
  end

  it 'does not attach a captured collection to a shadowing block parameter' do
    report = analyze('bag = Bag.new; [[]].each { |bag| [].chain(bag).first }')
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Bag#each')
  end

  [
    'items = [Bag.new.map]; items.first.first',
    'items = [Bag.new.map]; 1.times { [].chain(*items).first }',
    'items = [].chain(Bag.new.map); [items].sample.first',
    'items = [].chain(Bag.new.map); [items].shift.first',
    'items = [].chain(Bag.new.map); a, b = items, nil; a.first',
    'items = [].chain(Bag.new.map); other = nil; other ||= items; other.first',
    'items = begin; [].chain(Bag.new.map); end; items.first',
    'items = [].chain(Bag.new.map); closure = -> { items }; closure.call.first',
    'items = [].chain(Bag.new.map); [1].map { items }.first.first',
    '[1].map { [].chain(Bag.new.map) }.first.first',
    '[[].chain(Bag.new.map)].each(&:first)',
    '{x: [].chain(Bag.new.map)}.values.first.first',
    'def self.read = [[].chain(Bag.new.map)]; read.last.first',
    'def self.read; yield [].chain(Bag.new.map); end; read(&:first)'
  ].each do |expression|
    it "follows the iterator passed through #{expression}" do
      candidates = analyze(expression).actionable_candidates.map { |finding| finding.node.symbol_id }

      expect(candidates).not_to include('Bag#each')
      expect(candidates).to include('Unrelated#each')
    end
  end

  [
    '[].compact.chain(Bag.new.map).first',
    '[1].map { |i| i }.zip(Bag.new.map)',
    '[].compact.chain(Bag.new).first',
    'class Wrapper; def chain(arg) = arg; end; Wrapper.new.chain(Bag.new.map).first',
    'class Wrapper; def zip(arg) = yield(arg); end; Wrapper.new.zip(Bag.new.map) { |it| it.first }',
    'class Wrapper; def chain(arg) = @arg = arg; def read = @arg.first; end; w = Wrapper.new; w.chain(Bag.new.map); w.read'
  ].each do |expression|
    it "protects the argument when the implementation of #{expression} can pass it on" do
      report = analyze(expression)
      candidates = report.actionable_candidates.map { |finding| finding.node.symbol_id }

      expect(candidates).not_to include('Bag#each')
      expect(candidates).to include('Unrelated#each')
      expect(runtime_methods(report)).not_to include('Bag#each')
    end
  end

  [
    'class Enumerator::Chain; def first = super; end; [].chain(Bag.new.map).first',
    'class Enumerator::Chain; def size = to_a.size; end; [].chain(Bag.new.map).size',
    'class Enumerator::Chain; def inspect = to_a.inspect; end; [].chain(Bag.new).inspect',
    'class Enumerator::Chain; def first(*) = to_a.first; end; [].chain(Bag.new.map).first(0)',
    'class Enumerator::Chain; def first = yield self; end; [].chain(Bag.new).first { |it| it.to_a }',
    'class Enumerator::Chain; def first = @saved = self; end; [].chain(Bag.new.map).first.to_a',
    'module M; def take(*) = to_a.first; end; Enumerator::Chain.prepend M; [].chain(Bag.new).take(0)',
    'class Enumerator; def size = to_a.size; end; Bag.new.map.size',
    'class Enumerator; def first(*) = to_a.first; end; Bag.new.map.first(0)',
    'class Enumerator; def first = to_a[0]; end; [].chain(Bag.new).first',
    'class Enumerator::Lazy; def first = force[0]; end; [].chain(Bag.new).lazy.first',
    'class Enumerator::Chain; alias read each; def each(&b) = read(&b); end; [].chain(Bag.new.map).first',
    'module M; def each(&b) = super; end; Enumerator::Chain.prepend M; [].chain(Bag.new).first',
    'class Array; def zip(*args) = args.map(&:to_a); end; [1].zip(Bag.new)',
    'class Array; def chain(*) = super; end; [].chain(Bag.new).first'
  ].each do |expression|
    it "retains the inputs of a potentially delegating override in #{expression}" do
      report = analyze(expression)
      candidates = report.actionable_candidates.map { |finding| finding.node.symbol_id }

      expect(candidates).not_to include('Bag#each')
      expect(candidates).to include('Unrelated#each')
    end
  end

  it 'uses the reopened chain table without traversing its inputs' do
    report = analyze(<<~RUBY)
      class Enumerator::Chain
        def first = :specific
      end
      Bag.new.chain([1]).first
    RUBY

    expect(runtime_methods(report)).to include('Enumerator::Chain#first')
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Bag#each', 'Unrelated#each')
  end

  it 'enters a reopened Chain#each when the inherited first requests iteration' do
    report = analyze(<<~RUBY)
      class Enumerator::Chain
        def each = yield(7)
      end
      [].chain(Bag.new).first
    RUBY

    expect(runtime_methods(report)).to include('Enumerator::Chain#each')
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Bag#each', 'Unrelated#each')
  end

  it 'keeps producer overrides and receivers outside Enumerable out of native argument dispatch' do
    report = analyze(<<~RUBY)
      class Custom
        include Enumerable
        def chain(*) = []
        def zip(*) = []
      end
      class Unrelated
        def method_missing(*) = []
      end
      Custom.new.chain(Bag.new).first
      Custom.new.zip(Bag.new)
      Unrelated.new.zip(Bag.new)
    RUBY

    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Bag#each', 'Unrelated#each')
  end

  it 'preserves the test domain and the original caller body' do
    report = analyze(<<~RUBY, test: 'App.run')
      module App
        module_function
        def run
          [].chain(Bag.new.map).first
        end
      end
    RUBY

    expect(report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] })
      .to include('Bag#each' => :test_only_reachable)
    expect(runtime_methods(report)).not_to include('Bag#each')
  end
end
