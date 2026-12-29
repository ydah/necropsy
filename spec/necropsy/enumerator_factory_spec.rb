# frozen_string_literal: true

RSpec.describe 'Enumerator factories' do
  def analyze(source, test: nil, scheduler: nil)
    code = <<~RUBY
      class Bag
        include Enumerable
        def each = yield(4)
        def rows(n = 0) = yield(n)
        def lookup(key:) = yield(key)
        def self.rows = yield(0)
        private def hidden = yield(1)
      end
      class Unrelated
        def each = yield(0)
        def rows = yield(0)
      end
      Unrelated.new
      #{source}
    RUBY
    files = { 'bin/run.rb' => code }
    files['spec/run_spec.rb'] = test if test
    files['config/jobs.yml'] = "handler: #{scheduler}\n" if scheduler
    with_project(files: files) do |root|
      Necropsy.analyze(root: root).tap { |report| expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true) }
    end
  end

  def runtime_methods(report)
    report.graph.method_nodes.select { |node| report.reachability.runtime_paths.key?(node.graph_id) }.map(&:symbol_id)
  end

  def candidates(report)
    report.actionable_candidates.map { |finding| finding.node.symbol_id }
  end

  {
    'Bag.new.to_enum.next' => 'Bag#each',
    'it = Bag.new.enum_for; copy = it; it = nil; copy.first' => 'Bag#each',
    'Bag.new.public_send(:to_enum).lazy.take(1).force' => 'Bag#each',
    'Bag.new.to_enum(:map).first' => 'Bag#each',
    'Bag.new.enum_for(:reverse_each).to_a' => 'Bag#each',
    '[].chain(Bag.new.enum_for).first' => 'Bag#each',
    '[1].zip(Bag.new.to_enum)' => 'Bag#each',
    'Bag.new.to_enum(:rows, 3).peek' => 'Bag#rows',
    'Bag.new.enum_for("rows").each { |n| n }' => 'Bag#rows',
    'name = :rows; Bag.new.enum_for(name).first' => 'Bag#rows',
    'factory = :to_enum; Bag.new.send(factory, :rows).first' => 'Bag#rows',
    'Bag.new.enum_for(*[:rows, 1]).next' => 'Bag#rows',
    'args = [:rows]; Bag.new.send(:enum_for, *args).first' => 'Bag#rows',
    'Bag.new.send(:enum_for, :rows, 1).to_a' => 'Bag#rows',
    'Bag.new.to_enum(:lookup, key: 7).next' => 'Bag#lookup',
    'Bag.new.enum_for(:hidden).first' => 'Bag#hidden',
    'Bag.enum_for(:rows).first' => 'Bag.rows',
    'Bag.new.to_enum(:rows).to_enum.first' => 'Bag#rows',
    'Bag.new.map.to_enum(:map).first' => 'Bag#each',
    'Bag.new.map.to_enum(:next).first' => 'Bag#each',
    '[].chain(Bag.new).to_enum.first' => 'Bag#each',
    '[:ready].chain(Bag.new).enum_for(:each).first(2)' => 'Bag#each'
  }.each do |expression, target|
    it "dispatches #{expression} on the original receiver" do
      report = analyze(expression)
      expect(runtime_methods(report)).to contain_exactly(target)
      expect(candidates(report)).to include('Unrelated#each', 'Unrelated#rows')
    end
  end

  it 'preserves finite alternatives and forwarded keyword shape' do
    report = analyze(<<~RUBY)
      method = ARGV.empty? ? :each : :rows
      Bag.new.to_enum(method).first
      Bag.new.__send__(:enum_for, :lookup, key: 1).first
    RUBY
    expect(runtime_methods(report)).to contain_exactly('Bag#each', 'Bag#rows', 'Bag#lookup')
    site = report.graph.call_sites.find { |call| call.message == 'lookup' }
    expect(site.metadata.fetch('arguments')).to eq('complete' => true, 'keywords' => ['key'], 'positional_count' => 0)
  end

  it 'does not invoke the method until a nonempty read' do
    report = analyze(<<~RUBY)
      Bag.new.to_enum
      Bag.new.map.to_enum
      Bag.new.enum_for(:rows) { 7 }.size
      Bag.new.to_enum(:rows).take(0)
      Bag.new.enum_for(ENV.fetch('SELECTOR'))
      [].chain(Bag.new).enum_for
      [1].lazy.zip(Bag.new.to_enum)
    RUBY
    expect(candidates(report)).to include('Bag#each', 'Bag#rows')
  end

  [
    'Bag.new.map.to_enum(:size).first',
    'Bag.new.map.to_enum(:inspect).first',
    'Bag.new.map.to_enum(:rewind).first',
    'Bag.new.map.to_enum(:class).first',
    'Bag.new.map.to_enum(:to_enum).first',
    'Bag.new.to_enum(:first, 0).first',
    'Bag.new.map.enum_for(:first, 0).first',
    '[].chain(Bag.new).to_enum(:take, 0).first',
    '[:ready].chain(Bag.new).to_enum(:first, 1).first',
    '[:ready].chain(Bag.new).send(:enum_for, :take, 1).first',
    '[:ready].chain(Bag.new).to_enum.first',
    '[:ready].chain(Bag.new).enum_for(:each).lazy.take(1).force'
  ].each do |expression|
    it "leaves the underlying iterator unconsumed for #{expression}" do
      report = analyze(expression)

      expect(runtime_methods(report)).to be_empty
      expect(candidates(report)).to include('Bag#each')
    end
  end

  it 'uses the stored count when the selected method reads more than the outer consumer' do
    report = analyze('[:ready].chain(Bag.new).to_enum(:take, 2).first')
    expect(runtime_methods(report)).to include('Bag#each')
  end

  it 'allows an overridden selector to read its receiver despite a stored zero count' do
    report = analyze(<<~RUBY)
      class Enumerator
        def take(*) = to_a
      end
      Bag.new.map.to_enum(:take, 0).first
    RUBY
    expect(runtime_methods(report)).to include('Enumerator#take')
    expect(candidates(report)).not_to include('Bag#each')
  end

  it 'resolves an overridden passive reader that can iterate' do
    report = analyze(<<~RUBY)
      class Enumerator
        def size = to_a.length
      end
      Bag.new.map.to_enum(:size).first
    RUBY

    expect(runtime_methods(report)).to include('Enumerator#size')
    expect(candidates(report)).not_to include('Bag#each')
    expect(candidates(report)).to include('Unrelated#each')
  end

  %w[size inspect rewind].each do |selector|
    it "protects an overridden input #{selector} that a native reader may call" do
      report = analyze(<<~RUBY)
        class Bag
          def #{selector}; each {}; nil; end
        end
        Bag.new.map.to_enum(:#{selector}).first
      RUBY

      expect(candidates(report)).not_to include('Bag#each', "Bag##{selector}")
      expect(candidates(report)).to include('Unrelated#each')
    end
  end

  it 'leaves the selected reader unused when a replaced terminal reader does not iterate' do
    report = analyze(<<~RUBY)
      class Enumerator
        def first = :ready
        def size = to_a.length
      end
      Bag.new.map.to_enum(:size).first
    RUBY

    expect(runtime_methods(report)).to contain_exactly('Enumerator#first')
    expect(candidates(report)).to include('Bag#each', 'Enumerator#size')
  end

  it 'preserves a selected reader replaced by a test mixin' do
    test = <<~RUBY
      module SizeOverride
        def size = to_a.length
      end
      Enumerator.prepend SizeOverride
      App.run
    RUBY
    report = analyze(<<~RUBY, test: test)
      class App
        def self.run = Bag.new.map.to_enum(:size).first
      end
      App.run
    RUBY

    expect(runtime_methods(report)).to contain_exactly('App.run')
    expect(candidates(report)).not_to include('Bag#each')
    expect(candidates(report)).to include('Unrelated#each')
  end

  it 'does not follow an absent size callback through an explicit factory' do
    report = analyze(<<~RUBY)
      class Bag
        def size; each {}; 1; end
      end
      Bag.new.map.to_enum.to_enum(:size).first
    RUBY

    expect(candidates(report)).to include('Bag#size', 'Bag#each')
  end

  it 'keeps an escaped nested iterator when its receiver can still be consumed' do
    report = analyze('def self.build = Bag.new.map.to_enum; build.first')

    expect(candidates(report)).not_to include('Bag#each')
    expect(candidates(report)).to include('Unrelated#each')
  end

  it 'keeps built-in factory reads separate from unrelated user methods' do
    report = analyze(<<~RUBY)
      Bag.new
      [1].to_enum.next
      {}.enum_for.to_a
      (1..3).to_enum.first
    RUBY

    expect(runtime_methods(report)).to be_empty
    expect(candidates(report)).to include('Bag#each', 'Unrelated#each')
  end

  it 'follows a replacement for the built-in each without activating unrelated classes' do
    report = analyze('class Range; def each = yield(1); end; (1..3).to_enum.next')

    expect(runtime_methods(report)).to eq(['Range#each'])
    expect(candidates(report)).to include('Bag#each', 'Unrelated#each')
  end

  it 'checks only the known receiver when the target name is dynamic' do
    report = analyze('Bag.new.enum_for(ENV.fetch("SELECTOR")).next')
    expect(runtime_methods(report)).to be_empty
    expect(candidates(report)).not_to include('Bag#each', 'Bag#rows', 'Bag#hidden')
    expect(candidates(report)).to include('Bag.rows', 'Unrelated#each', 'Unrelated#rows')
  end

  it 'keeps all native factory receivers in a joined value' do
    report = analyze('bag = ARGV.empty? ? Bag.new : Unrelated.new; bag.enum_for(:rows).first')
    expect(runtime_methods(report)).to contain_exactly('Bag#rows', 'Unrelated#rows')
    expect(candidates(report)).to include('Bag#each', 'Unrelated#each')
  end

  it 'filters the branch whose factory was overridden' do
    report = analyze(<<~RUBY)
      class Unrelated
        def enum_for(*) = []
      end
      bag = ARGV.empty? ? Bag.new : Unrelated.new
      bag.enum_for(:rows).first
    RUBY
    expect(runtime_methods(report)).to contain_exactly('Bag#rows', 'Unrelated#enum_for')
    expect(candidates(report)).to include('Unrelated#rows')
  end

  it 'keeps an unknown receiver from turning a named read into a proven call' do
    report = analyze('def self.use(bag) = bag.enum_for(:rows).first; use(Bag.new)')
    expect(candidates(report)).not_to include('Bag#rows')
    expect(runtime_methods(report)).not_to include('Bag#rows')
    expect(candidates(report)).to include('Bag#each')
  end

  it 'recognizes the current method in an iterator fallback' do
    report = analyze(<<~RUBY)
      class Bag
        def walk
          return enum_for(__method__) unless block_given?
          yield 1
        end
      end
      Bag.new.walk.first
    RUBY
    site = report.graph.call_sites.find { |call| call.message == 'enum_for' }
    expect(site.metadata.fetch('enumerator_methods')).to eq(['walk'])
    expect(candidates(report)).to include('Bag#each', 'Bag#rows')
  end

  it 'checks the receiver for a factory override' do
    report = analyze(<<~RUBY)
      class Replacement
        def first = 4
      end
      class Bag
        def enum_for(*) = Replacement.new
      end
      Bag.new.enum_for(:rows).first
    RUBY
    expect(runtime_methods(report)).to contain_exactly('Bag#enum_for', 'Replacement#first')
    expect(candidates(report)).to include('Bag#rows')
  end

  it 'resolves a literal alias for an inherited factory without matching other receivers' do
    report = analyze(<<~RUBY)
      class Bag
        alias walk enum_for
      end
      class Unrelated
        def walk(*) = []
      end
      bag = Bag.new
      bag.walk(:rows).first
      Unrelated.new.walk(:rows).first
    RUBY
    expect(runtime_methods(report)).to include('Bag#rows', 'Unrelated#walk')
    expect(candidates(report)).to include('Unrelated#rows')
  end

  it 'keeps an alias of a replacement method separate from the built-in factory' do
    report = analyze('class Bag; def enum_for(*) = []; alias_method :walk, :enum_for; end; Bag.new.walk(:rows).first')
    expect(candidates(report)).to include('Bag#rows')
  end

  [
    'class Bag; def enum_for(*) = super; end; Bag.new.enum_for(:rows).first',
    'class Bag; def to_enum(*) = super(:rows); end; Bag.new.to_enum.next'
  ].each do |expression|
    it "retains a native call through #{expression}" do
      report = analyze(expression)
      expect(candidates(report)).not_to include('Bag#rows')
      expect(candidates(report)).to include('Unrelated#rows', 'Bag#each')
    end
  end

  it 'appends reader arguments to the original positional arguments' do
    report = analyze('class Bag; def pair(a, b) = yield(a, b); end; Bag.new.enum_for(:pair, 1).each(2) { |a, b| a + b }')
    expect(runtime_methods(report)).to contain_exactly('Bag#pair')
    site = report.graph.call_sites.find { |call| call.message == 'pair' }
    expect(site.metadata.dig('arguments', 'positional_count')).to eq(2)
  end

  [
    'it.each {}; it.each(1) {} rescue nil',
    'begin; it.each(1) {}; rescue ArgumentError; end; it.each {}',
    'it.each(1); it.first',
    'it.first; it.each(1) {} rescue nil'
  ].each do |readers|
    it "preserves the valid zero-argument read in #{readers}" do
      report = analyze("it = Bag.new.to_enum; #{readers}")

      expect(runtime_methods(report)).to include('Bag#each')
      expect(candidates(report)).to include('Unrelated#each')
    end
  end

  it 'checks each reader shape when every call has an incompatible arity' do
    report = analyze(<<~RUBY)
      class Bag
        def pair(a, b) = yield(a, b)
      end
      it = Bag.new.to_enum(:pair)
      begin; it.each {}; rescue ArgumentError; end
      it.each(1) {} rescue nil
    RUBY

    sites = report.graph.call_sites.select { |site| site.message == 'pair' }
    expect(sites.map { |site| site.metadata.dig('arguments', 'positional_count') }).to contain_exactly(0, 1)
    expect(runtime_methods(report)).not_to include('Bag#pair')
  end

  it 'forwards arguments through a nested factory reader' do
    report = analyze(<<~RUBY)
      class Bag
        def pair(a, b) = yield(a, b)
      end
      Bag.new.enum_for(:pair, 1).to_enum.each(2) {}
    RUBY

    expect(runtime_methods(report)).to contain_exactly('Bag#pair')
  end

  it 'passes keyword hashes positionally when the reader adds arguments' do
    report = analyze('class Bag; def pair(a, b) = yield(a, b); end; Bag.new.enum_for(:pair, key: 1).to_a(value: 2)')
    expect(runtime_methods(report)).to contain_exactly('Bag#pair')
    site = report.graph.call_sites.find { |call| call.message == 'pair' }
    expect(site.metadata.fetch('arguments')).to eq('complete' => true, 'keywords' => [], 'positional_count' => 2)
  end

  it 'dispatches a custom collection method instead of its Enumerable implementation' do
    report = analyze('class Bag; def map = yield(1); end; Bag.new.enum_for(:map).first')
    expect(runtime_methods(report)).to contain_exactly('Bag#map')
    expect(candidates(report)).to include('Bag#each')
  end

  it 'protects an escaped iterator and its helpers without marking them as executed' do
    report = analyze(<<~RUBY)
      class Bag
        def entries_for = enum_for(:pending)
        def pending = yield(work)
        private def work = 1
      end
      Bag.new.entries_for
    RUBY
    expect(candidates(report)).not_to include('Bag#pending', 'Bag#work')
    expect(runtime_methods(report)).to contain_exactly('Bag#entries_for')
  end

  it 'keeps an iterator target eligible when the only producer is unreachable' do
    report = analyze('class Bag; def unused = enum_for(:rows); end; Bag.new')

    expect(candidates(report)).to include('Bag#unused', 'Bag#rows')
    expect(runtime_methods(report)).to be_empty
  end

  it 'keeps the possible target when tests call the production factory' do
    report = analyze('class Bag; def staged = enum_for(:rows); end', test: 'Bag.new.staged.next')

    expect(candidates(report)).not_to include('Bag#staged', 'Bag#rows')
    expect(runtime_methods(report)).to be_empty
  end

  it 'keeps the whole deferred path when a scheduler can reach the producer' do
    report = analyze(<<~RUBY, scheduler: 'start_task')
      class Bag
        def start_task = prepare
        private def prepare = enum_for(:pending)
        private def pending = yield(work)
        private def work = 1
      end
    RUBY

    expect(candidates(report)).not_to include('Bag#start_task', 'Bag#prepare', 'Bag#pending', 'Bag#work')
    expect(runtime_methods(report)).to be_empty
  end

  it 'retains the target of an independent uncertain call even if a producer is unreachable' do
    report = analyze(<<~RUBY, scheduler: 'start_task')
      class Bag
        def unused = enum_for(:rows)
        def start_task = rows {}
      end
    RUBY

    expect(candidates(report)).not_to include('Bag#rows')
    expect(candidates(report)).to include('Bag#unused')
  end

  it 'keeps iteration in tests out of runtime reachability' do
    report = analyze('', test: 'Bag.new.enum_for(:rows).next')
    expect(runtime_methods(report)).to be_empty
    expect(report.findings).to include(have_attributes(node: have_attributes(symbol_id: 'Bag#rows'), classification: :test_only_reachable))
  end
end
