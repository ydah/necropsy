# frozen_string_literal: true

RSpec.describe 'arguments that trigger implicit Ruby conversions' do
  def analyze(body)
    definitions = <<~RUBY
      class Callback
        private def to_proc = ->(value) { value }
      end
      class Other
        private def to_proc = ->(value) { value }
      end
    RUBY
    with_project(files: { 'bin/run.rb' => definitions + body }) do |root|
      Necropsy.analyze(root: root).tap do |report|
        expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      end
    end
  end

  def statuses(report)
    report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
  end

  def expect_only_callback(report)
    expect(statuses(report)).not_to have_key('Callback#to_proc')
    expect(statuses(report)).to include('Other#to_proc' => :unreachable)
  end

  it 'passes typed arguments to the initializer' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def initialize(ignored, callback) = [1].map(&callback)
      end
      Consumer.new(Other.new, Callback.new)
    RUBY
  end

  it 'passes typed arguments to an explicit super' do
    expect_only_callback(analyze(<<~RUBY))
      class Parent
        def run(callback) = [1].map(&callback)
      end
      class Consumer < Parent
        def run = super(Callback.new)
      end
      Consumer.new.run
    RUBY
  end

  ['Consumer.run(*[Other.new, Callback.new])', 'list = [Other.new, Callback.new]; Consumer.send(:run, *list)'].each do |operation|
    it "uses the correct expanded positional argument in #{operation}" do
      expect_only_callback(analyze(<<~RUBY))
        class Consumer
          def self.run(first, second) = [1].map(&second)
        end
        #{operation}
      RUBY
    end
  end

  it 'keeps conversions conditional when the input may be nil' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(callback) = [1].map(&callback)
      end
      Consumer.run(ARGV.empty? ? Callback.new : nil)
    RUBY
    expect(statuses(report)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
  end

  it 'retains conditional and expanded operands of Kernel conversions' do
    report = analyze(<<~RUBY)
      class Values
        def to_ary = []
        def to_hash = {}
      end
      Array(*[Values.new])
      Hash(ARGV.empty? ? Values.new : nil)
    RUBY
    expect(statuses(report)).not_to have_key('Values#to_ary')
    expect(statuses(report)).to include('Values#to_hash' => :blocked)
  end

  [
    ['value = Callback.new', 'Consumer.run'],
    ['value = Other.new', 'Consumer.run(Callback.new)'],
    ['value = Callback.new', 'Consumer.run(*[])'],
    ['value:', 'Consumer.run(value: Callback.new)'],
    ['value: Callback.new', 'Consumer.run'],
    ['value: Other.new', 'Consumer.run(value: Callback.new)'],
    ['ignored, value:', 'Consumer.send(:run, Other.new, value: Callback.new)'],
    ['value = Callback.new, tail', 'Consumer.run(Other.new)'],
    ['ignored = Other.new, value', 'Consumer.run(Other.new, Callback.new)'],
    ['*others, value', 'Consumer.run(Other.new, Callback.new)']
  ].each do |parameters, call|
    it "binds #{parameters} when called as #{call}" do
      expect_only_callback(analyze(<<~RUBY))
        class Consumer
          def self.run(#{parameters}) = [1].map(&value)
        end
        #{call}
      RUBY
    end
  end

  it 'forwards keyword arguments to initialize and keeps overrides separate from defaults' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def initialize(value: Other.new) = [1].map(&value)
      end
      Consumer.new(value: Callback.new)
    RUBY
  end

  it 'does not use default conversions when nil was passed explicitly' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(a = Callback.new, b: Other.new)
          [1].map(&a)
          [1].map(&b)
        end
      end
      Consumer.run(nil, b: nil)
    RUBY
    expect(statuses(report)).to include('Callback#to_proc' => :unreachable, 'Other#to_proc' => :unreachable)
  end

  it 'keeps distinct callback evidence for two keyword slots, including a cache hit' do
    source = <<~RUBY
      class First; def to_proc = ->(value) { value }; end
      class Second; def to_proc = ->(value) { value }; end
      class Consumer
        def self.run(a:, b: Second.new)
          [1].map(&a)
          [1].map(&b)
        end
      end
      Consumer.run(a: First.new)
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      reports = Array.new(2) { Necropsy.analyze(root: root, profile: true) }
      expect(reports.map { |report| report.performance_profile['scan_cache_status'] }).to eq(%w[miss hit])
      reports.each do |report|
        expect(report.findings).to be_empty
        calls = report.graph.call_sites.select { |site| site.message == 'to_proc' }
        expect(calls.map(&:receiver_name)).to contain_exactly('First', 'Second')
        expect(calls.map(&:call_site_id).uniq.size).to eq(2)
        expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      end
    end
  end

  it 'keeps keyword conversion in a test on the test path' do
    with_project(files: {
                   'lib/consumer.rb' => <<~RUBY,
                     class Callback; def to_proc = ->(x) { x }; end
                     class Consumer; def self.run(value:) = [1].map(&value); end
                   RUBY
                   'spec/run_spec.rb' => 'Consumer.run(value: Callback.new)'
                 }) do |root|
      expect(statuses(Necropsy.analyze(root: root))).to include('Callback#to_proc' => :test_only_reachable)
    end
  end

  it 'keeps the original parameter through local copies and a later reassignment' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def self.run(first, value:)
          copy = value
          value = first
          again = copy
          [1].map(&again)
        end
      end
      Consumer.run(Other.new, value: Callback.new)
    RUBY
  end

  it 'distinguishes a captured converter from a shadowing block parameter' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(value, other)
          1.times { [1].map(&value) }
          [nil].each { |other| [1].map(&other) }
        end
      end
      Consumer.run(Callback.new, Other.new)
    RUBY
    expect_only_callback(report)
  end

  it 'uses parameters of a defined method' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        define_method(:run) { |value| [1].map(&value) }
      end
      Consumer.new.run(Callback.new)
    RUBY
  end

  it 'keeps a possible converter after joining a parameter and nil' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(value)
          converter = ARGV.empty? ? value : nil
          [1].map(&converter)
        end
      end
      Consumer.run(Callback.new)
    RUBY
    expect(statuses(report)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
  end
end
