# frozen_string_literal: true

RSpec.describe 'arity-dependent conversion calls' do
  def analyze(body, main, test: nil, extra: nil)
    files = {
      'lib/consumer.rb' => <<~RUBY,
        class Callback
          def to_proc = ->(value) { value }
        end
        class Other
          def to_proc = ->(value) { value }
        end
        class Consumer
          #{body}
        end
      RUBY
      'bin/run.rb' => "require_relative '../lib/consumer'\n#{main}\n"
    }
    files['spec/run_spec.rb'] = test if test
    files['.necropsy.yml'] = "entry_points:\n  extra: ['#{extra}']\n" if extra
    with_project(files: files) do |root|
      Necropsy.analyze(root: root).tap do |report|
        expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      end
    end
  end

  def callback(report)
    report.findings.find { |finding| finding.node.symbol_id == 'Callback#to_proc' }
  end

  [
    ['def run(cb, *) = [1].map(&cb)', 'def start(*) = run(Callback.new, *)'],
    ['def run(cb, *) = [1].map(&cb)', 'def start(...) = run(Callback.new, ...)'],
    ['def run(cb = Callback.new) = [1].map(&cb)', 'def start(*args) = run(*args)'],
    ['def run(*args, cb) = [1].map(&cb)', 'def start(*args) = run(*args, Callback.new)'],
    ['def run(cb, *) = [1].map(&cb)', 'def start(cb = Callback.new, *args) = run(cb, *args)']
  ].each do |sink, wrapper|
    it "keeps the converter reached from the configured entry point #{wrapper}" do
      report = analyze("#{sink}; #{wrapper}", '', extra: 'Consumer#start')
      expect(callback(report)&.actionable?).not_to be(true)
    end
  end

  it 'counts a hash when a rest-only method receives keywords' do
    report = analyze(<<~RUBY, 'Consumer.new.start(flag: true)')
      def run(cb, options) = [1].map(&cb)
      def start(*args) = run(Callback.new, *args)
    RUBY
    expect(callback(report)).to be_nil
  end

  it 'does not reject a call because a splat has unknown length' do
    report = analyze(<<~RUBY, 'Consumer.new.start(*Consumer.values)')
      def self.values = [1, 2]
      def run(cb, x, y) = [1].map(&cb)
      def start(*args) = run(Callback.new, *args)
    RUBY
    expect(callback(report)&.actionable?).not_to be(true)
  end

  ['def run(cb = Callback.new) = [1].map(&cb); def start(*args) = run(*args)',
   'def run(*args, cb) = [1].map(&cb); def start(*args) = run(Callback.new, *args)'].each do |body|
    it "keeps the test-only arity separate for #{body}" do
      report = analyze(body, 'Consumer.new.start(Other.new)', test: 'Consumer.new.start')
      expect(callback(report).classification).to eq(:test_only_reachable)
    end

    it "keeps a dormant arity out of production for #{body}" do
      report = analyze(body, 'Consumer.new.start(Other.new); class Dormant; def self.cold = Consumer.new.start; end')
      expect(callback(report).classification).to eq(:unreachable)
    end
  end

  it 'adds a possible default for a configured method without a known caller' do
    report = analyze('def start(cb = Callback.new) = [1].map(&cb)', '', extra: 'Consumer#start')
    expect(callback(report)&.actionable?).not_to be(true)
  end

  it 'keeps the configured call when a recursive forwarding edge is present' do
    report = analyze(<<~RUBY, '', extra: 'Consumer#start')
      def run(cb, *) = [1].map(&cb)
      def start(flag = true, *args)
        return start(false, *args) if flag

        run(Callback.new, *args)
      end
    RUBY
    expect(callback(report)&.actionable?).not_to be(true)
  end

  it 'keeps the configured default when an ordinary caller supplies a value' do
    report = analyze(<<~RUBY, 'Consumer.new.start(Other.new)', extra: 'Consumer#start')
      def run(cb = Callback.new) = [1].map(&cb)
      def start(...) = run(...)
    RUBY
    expect(callback(report)&.actionable?).not_to be(true)
  end

  it 'does not count keywords twice when keyword rest is separate' do
    report = analyze(<<~RUBY, 'Consumer.new.start(flag: true)')
      def run(cb, **) = [1].map(&cb)
      def start(*args, **opts) = run(Callback.new, *args, **opts)
    RUBY
    expect(callback(report)).to be_nil
  end

  it 'accounts for dynamic keywords passed to a rest-only method' do
    report = analyze(<<~RUBY, 'values = {flag: true}; Consumer.new.start(**values)')
      def run(cb, options) = [1].map(&cb)
      def start(*args) = run(Callback.new, *args)
    RUBY
    expect(callback(report)&.actionable?).not_to be(true)
  end

  it 'distinguishes calls through multiple relays and an alias' do
    report = analyze(<<~RUBY, 'Consumer.new.start(Other.new)', test: 'Consumer.new.start')
      def run(cb = Callback.new, *) = [1].map(&cb)
      def relay(*args) = run(*args)
      alias pass relay
      def start(*args) = pass(*args)
    RUBY
    expect(callback(report).classification).to eq(:test_only_reachable)
  end

  it 'preserves the first and last inputs when rest widths grow across a branching chain' do
    chain = Array.new(14) do |i|
      "def f#{i}(*args); flag ? f#{i + 1}(*args, *args) : f#{i + 1}(*args, *args, 1); end"
    end
    report = analyze(<<~RUBY, 'Consumer.new.f0(Callback.new, Other.new)')
      def flag = true
      #{chain.join("\n")}
      def f14(*args) = run(*args)
      def run(first, *, last)
        [1].map(&first)
        [1].map(&last)
      end
    RUBY
    expect(callback(report)).to be_nil
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Other#to_proc')
  end

  [
    [Array.new(16) { |i| "x#{i}" }, 'x0'],
    [Array.new(16) { |i| "x#{i} = nil" }, 'x15'],
    [Array.new(16) { |i| "x#{i} = nil" } + ['*rest'], 'x15']
  ].each do |parameters, callback_name|
    it "retains the final width with #{parameters.last} after a narrower relay" do
      chain = Array.new(4) { |i| "def f#{i}(*args) = f#{i + 1}(*args, *args)" }
      report = analyze(<<~RUBY, 'Consumer.new.f0(Callback.new)')
        def narrow(unused = nil, *) = [1].map(&unused)
        def run(#{parameters.join(', ')}) = [1].map(&#{callback_name})
        #{chain.join("\n")}
        def f4(*args)
          narrow(nil, *args)
          pass(*args)
        end
        def pass(*args) = run(*args)
      RUBY
      expect(callback(report)).to be_nil
    end
  end

  [
    ['one = nil, cb = nil', '*args, Callback.new'],
    ['one = nil, two = nil, cb = nil, *rest', '*args, Callback.new'],
    ['one, cb = nil, *rest', '*args, Callback.new, *args'],
    ['one = nil, cb = nil, *rest, tail', '*args, Callback.new, Other.new']
  ].each do |parameters, args|
    it "allows intermediate numbers of arguments for an external call to run(#{args}) with #{parameters}" do
      report = analyze(<<~RUBY, '', extra: 'Consumer#start')
        def run(#{parameters}) = [1].map(&cb)
        def start(*args) = run(#{args})
      RUBY
      expect(callback(report)&.actionable?).not_to be(true)
    end
  end

  ['...', '*args, **opts', 'cb, *args, **opts'].each do |parameters|
    ['cb, options', '*first, cb, options'].each do |target|
      it "forwards a positional hash to (#{target}) through (#{parameters})" do
        report = analyze(<<~RUBY, 'Consumer.new.start(Callback.new, flag: nil)')
          def run(#{target}) = [1].map(&cb)
          def start(#{parameters}) = run(#{parameters})
        RUBY
        expect(callback(report)).to be_nil
      end
    end
  end

  it 'counts the keyword hash once when crossing multiple relays' do
    report = analyze(<<~RUBY, 'Consumer.new.start(Callback.new, flag: false)')
      def run(*front, cb, options) = [1].map(&cb)
      def pass(*args) = run(*args)
      def relay(*args, **opts) = pass(*args, **opts)
      def start(...) = relay(...)
    RUBY
    expect(callback(report)).to be_nil
  end

  it 'does not fill a positional hash with a keyword consumed by the wrapper' do
    report = analyze(<<~RUBY, 'Consumer.new.start(Callback.new, flag: true)')
      def run(*args, cb) = [1].map(&cb)
      def start(*args, flag:, **opts) = run(*args, **opts)
    RUBY
    expect(callback(report)).to be_nil
  end

  it 'does not activate a conversion with an empty keyword splat and an invalid arity' do
    report = analyze(<<~RUBY, 'Consumer.new.start(Callback.new) rescue nil')
      def run(cb, options) = [1].map(&cb)
      def start(...) = run(...)
    RUBY
    expect(callback(report)&.actionable?).to be(true)
  end

  it 'keeps equal positional counts with and without a keyword hash in their respective domains' do
    report = analyze(<<~RUBY, 'Consumer.new.start(Other.new)', test: 'Consumer.new.start(Other.new, flag: true)')
      def run(*args, cb, tail) = [1].map(&cb)
      def start(*args, **opts) = run(Callback.new, *args, **opts)
    RUBY
    expect(callback(report)).to be_nil
    other = report.findings.find { |finding| finding.node.symbol_id == 'Other#to_proc' }
    expect(other.classification).to eq(:test_only_reachable)
  end

  it 'matches a keyword passed across two forwarding boundaries before conversion' do
    report = analyze(<<~RUBY, 'Consumer.new.start(key: Callback.new)')
      def run(cb, *) = [1].map(&cb)
      def relay(*args, key:) = run(key, *args)
      def start(...) = relay(...)
    RUBY
    expect(callback(report)).to be_nil
  end

  it 'does not append an empty keyword hash to a fixed positional argument' do
    report = analyze(<<~RUBY, 'Consumer.new.start(Callback.new) rescue nil')
      def run(cb, options) = [1].map(&cb)
      def start(cb, **options) = run(cb, **options)
    RUBY
    expect(callback(report)&.actionable?).to be(true)
  end

  ['**{"x" => true}', '**string_keys', '**other', '**{**other}', '**mixed'].product(
    %w[run relay split pass]
  ).each do |keywords, name|
    it "counts the hash passed with #{keywords} through #{name}" do
      report = analyze(<<~RUBY, 'Consumer.new.start(Callback.new, {x: true})')
        def items = [Other.new]
        def string_keys = { "x" => true }
        def mixed = { "x" => true, y: true }
        def run(item, cb, options) = [1].map(&cb)
        def relay(...) = run(...)
        def split(*args, **opts) = run(*args, **opts)
        def pass(*args) = run(*args)
        def start(cb, other) = #{name}(*items, cb, #{keywords})
      RUBY
      expect(callback(report)&.actionable?).not_to be(true)
    end
  end

  ['**{}', '**empty', '**nil'].each do |keywords|
    it "does not pack an empty hash from #{keywords} beside a returned array" do
      report = analyze(<<~RUBY, 'Consumer.new.start(Callback.new) rescue nil')
        def items = [Other.new]
        def empty = {}
        def run(item, cb, options) = [1].map(&cb)
        def start(cb) = run(*items, cb, #{keywords})
      RUBY
      expect(callback(report)&.actionable?).to be(true)
    end
  end
end
