# frozen_string_literal: true

RSpec.describe 'arguments that trigger implicit Ruby conversions' do
  def analyze(body, test: false)
    definitions = <<~RUBY
      class Callback
        private def to_proc = ->(value) { value }
      end
      class Other
        private def to_proc = ->(value) { value }
      end
    RUBY
    entry = test ? 'spec/use_spec.rb' : 'bin/run.rb'
    with_project(files: { entry => definitions + body }) do |root|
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
end
