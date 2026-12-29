# frozen_string_literal: true

RSpec.describe 'implicit iteration and conversion in Ruby syntax' do
  def analyze(expression, definitions: nil, test: false)
    definitions ||= <<~RUBY
      class Bag
        include Enumerable
        def each = yield(1)
        private def to_ary = [1]
        private def to_hash = { key: 1 }
      end
    RUBY
    files = { 'lib/bag.rb' => definitions, 'bin/run.rb' => "require_relative '../lib/bag'\n" }
    entry = test ? 'spec/run_spec.rb' : 'bin/run.rb'
    files[entry] = "#{files[entry]}#{expression}\n"
    with_project(files: files) do |root|
      Necropsy.analyze(root: root).tap { |report| expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true) }
    end
  end

  def runtime_methods(report)
    report.graph.method_nodes.select { |node| report.reachability.runtime_paths.key?(node.graph_id) }.map(&:symbol_id)
  end

  [
    'for x in Bag.new; x; end',
    'bag = Bag.new; for x in bag; x; end',
    'bag = ARGV.empty? ? Bag.new : []; for x in bag; x; end',
    'bag = ARGV.empty? ? Bag.new : []; [*bag]',
    'for x in Bag.new.map; x; end',
    'enum = Bag.new.map.with_index; for x in enum; x; end',
    'for n in [].chain(Bag.new); n; end',
    'enum = [].chain(Bag.new); [*enum]',
    'enum = Bag.new.lazy.map { |x| x }; for x in enum; x; end',
    '[*Bag.new]', '[*Bag.new.map]', 'enum = Bag.new.map; [*enum]',
    'def self.accept(*) = nil; accept(*Bag.new.map)', 'case 1; when *Bag.new then true; end'
  ].each do |expression|
    it "consumes the right receiver for #{expression}" do
      report = analyze(expression)
      expect(runtime_methods(report).grep(/Bag#/)).to eq(['Bag#each'])
    end
  end

  {
    'item = Bag.new; [*item]' => 'to_a',
    'def self.accept(*) = nil; accept(*Bag.new)' => 'to_a',
    'a, b = *Bag.new' => 'to_a',
    'a, b = Bag.new' => 'to_ary',
    '*a = Bag.new' => 'to_ary',
    'item = Bag.new; { **item }' => 'to_hash',
    'def self.accept(**) = nil; accept(**Bag.new)' => 'to_hash'
  }.each do |expression, conversion|
    it "calls only #{conversion}, including a private implementation, for #{expression}" do
      report = analyze(expression, definitions: <<~RUBY)
        class Bag
          include Enumerable
          def each = yield(1)
          private def to_a = [1]
          private def to_ary = [2]
          private def to_hash = { key: 3 }
        end
      RUBY

      expect(runtime_methods(report).grep(/Bag#/)).to eq(["Bag##{conversion}"])
    end
  end

  it 'dispatches for loops publicly and lets method_missing handle a private each' do
    report = analyze('for n in Bag.new; n; end', definitions: <<~RUBY)
      class Bag
        private def each = yield(0)
        def method_missing(name, *) = yield(1)
      end
    RUBY
    expect(runtime_methods(report)).to include('Bag#method_missing')
    site = report.graph.call_sites.find { |call| call.message == 'each' }
    expect(report.graph.method_lookup(site)).to be_partial
  end

  it 'rejects a private each when the lookup chain is complete' do
    report = analyze('for n in Bag.new; n; end', definitions: 'class Bag; private def each = yield(1); end')

    expect(runtime_methods(report)).to be_empty
    expect(report.findings.first).to be_actionable
  end

  ['[].map(&Bag.new)', 'input = Bag.new; copy = input; [1].map(&copy)',
   'class Parent; def run = 1; end; class Child < Parent; def run = super(&Bag.new); end; Child.new.run'].each do |expression|
    it "converts the block argument at the call site in #{expression}" do
      report = analyze(expression, definitions: <<~RUBY)
        class Bag
          def respond_to?(*) = false
          private def to_proc = callback
          private def callback = ->(item) { item }
        end
        class Other; def to_proc = nil; end
      RUBY
      expect(runtime_methods(report)).to include('Bag#to_proc', 'Bag#callback')
      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Bag#respond_to?', 'Other#to_proc')
    end
  end

  it 'invokes a singleton to_proc through a local alias' do
    report = analyze('converter = Bag; [1].map(&converter)', definitions: 'class Bag; def self.to_proc = ->(item) { item }; end')
    expect(runtime_methods(report)).to contain_exactly('Bag.to_proc')
  end

  it 'skips argument evaluation when safe navigation has a nil receiver' do
    report = analyze('receiver = nil; receiver&.use(Bag.read, &Bag.new)', definitions: <<~RUBY)
      class Bag
        def self.read = 1
        def initialize = nil
        def to_proc = ->(item) { item }
      end
    RUBY
    expect(runtime_methods(report)).to be_empty
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Bag.read', 'Bag#initialize', 'Bag#to_proc')
  end

  it 'bypasses conversion for an existing Proc or nil' do
    report = analyze('block = Bag.new { |item| item }; [1].map(&block); [].map(&nil)', definitions: <<~RUBY)
      class Bag < Proc
        def to_proc = self
      end
    RUBY
    expect(report.findings.first).to be_actionable
  end

  it 'keeps a block conversion in the test domain' do
    report = analyze('[1].map(&Bag.new)', definitions: 'class Bag; def to_proc = ->(item) { item }; end', test: true)
    expect(runtime_methods(report)).to be_empty
    expect(report.findings.first.classification).to eq(:test_only_reachable)
  end

  ['Consumer.new.run(Other.new, Bag.new)', 'Consumer.new.send(:run, Other.new, Bag.new)'].each do |expression|
    it "keeps the block conversion tied to the correct positional argument of #{expression}" do
      report = analyze(expression, definitions: <<~RUBY)
        class Parent; def run = 1; end
        class Consumer < Parent; def run(ignored, converter) = super(&converter); end
        class Bag; private def to_proc = ->(x) { x }; end
        class Other; def to_proc = -> { 1 }; end
      RUBY
      expect(runtime_methods(report)).to include('Consumer#run', 'Bag#to_proc')
      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Other#to_proc')
    end
  end

  it 'uses typed class objects as forwarded block arguments' do
    report = analyze('Consumer.map(Bag)', definitions: <<~RUBY)
      class Consumer; def self.map(converter) = [1].map(&converter); end
      class Bag; def self.to_proc = ->(x) { x }; end
    RUBY
    expect(runtime_methods(report)).to contain_exactly('Consumer.map', 'Bag.to_proc')
  end

  it 'follows conversion hooks on a forwarded block argument' do
    report = analyze('Consumer.map(Bag.new)', definitions: <<~RUBY)
      class Consumer; def self.map(converter) = [1].map(&converter); end
      class Bag
        def respond_to_missing?(*) = true
        def method_missing(*) = ->(x) { x }
      end
    RUBY
    expect(runtime_methods(report)).to include('Bag#respond_to_missing?', 'Bag#method_missing')
  end

  it 'does not convert overwritten arguments or Proc subclasses' do
    report = analyze('Consumer.map(Bag.new, Callable.new { |x| x })', definitions: <<~RUBY)
      class Consumer
        def self.map(first, second)
          first = nil
          [1].map(&first)
          [1].map(&second)
        end
      end
      class Bag; def to_proc = ->(x) { x }; end
      class Callable < Proc; def to_proc = self; end
    RUBY
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Bag#to_proc', 'Callable#to_proc')
  end

  ['[*Bag.new]', 'x, y = Bag.new', '{ **Bag.new }', '[1].map(&Bag.new)'].each do |expression|
    it "checks custom availability hooks before converting #{expression}" do
      report = analyze(expression, definitions: <<~RUBY)
        class Bag
          def respond_to_missing?(name, include_private) = true
          def method_missing(name, *) = { to_hash: {}, to_proc: ->(item) { item } }.fetch(name, [1])
        end
      RUBY
      expect(runtime_methods(report)).to include('Bag#respond_to_missing?', 'Bag#method_missing')
    end
  end

  it 'checks a respond_to? override even with a known conversion' do
    report = analyze('[*Bag.new]', definitions: <<~RUBY)
      class Bag
        def respond_to?(name, *) = true
        def to_a = [1]
        def respond_to_missing?(*) = false
      end
    RUBY
    expect(runtime_methods(report)).to contain_exactly('Bag#respond_to?', 'Bag#to_a')
  end

  it 'supports singleton receivers without activating instance methods' do
    report = analyze('for n in Bag; n; end; [*Bag]', definitions: <<~RUBY)
      class Bag
        def self.each = yield(1)
        def self.to_a = [1]
        def each = yield(2)
        def to_a = [2]
      end
    RUBY
    expect(runtime_methods(report)).to contain_exactly('Bag.each', 'Bag.to_a')
  end

  it 'does not convert objects already of the required type, including subclasses' do
    report = analyze('item = Items.new; [*item]; a, b = item; { **Options.new }', definitions: <<~RUBY)
      class Items < Array
        def to_a = [1]
        def to_ary = [1]
      end
      class Options < Hash
        def to_hash = {}
      end
    RUBY
    expect(runtime_methods(report)).to be_empty
  end

  it 'keeps test-only conversions and loops out of production' do
    report = analyze('for n in Bag.new; n; end; a, b = Bag.new; { **Bag.new }', test: true)

    expect(runtime_methods(report)).to be_empty
    expect(report.findings.map(&:classification)).to eq(%i[test_only_reachable test_only_reachable test_only_reachable])
  end

  it 'does not introduce broad conversions for forwarded or unknown arguments' do
    report = analyze('def self.run(*args, **opts); [*args]; { **opts }; end; run(1)')
    expect(report.findings.select { |entry| entry.node.owner == 'Bag' }).to all(be_actionable)
  end
end
