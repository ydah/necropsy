# frozen_string_literal: true

RSpec.describe 'conversion arguments captured by generated methods' do
  def statuses(setup, call = 'Consumer.new.start')
    converters = <<~RUBY
      class Callback
        private def to_proc = ->(value) { value }
      end
      class Other
        private def to_proc = ->(value) { value }
      end
      class Consumer
        def take(value) = [1].map(&value)
        #{setup}
      end
    RUBY
    with_project(files: { 'bin/run.rb' => converters + call }) do |root|
      report = Necropsy.analyze(root: root)
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
    end
  end

  it 'forwards a parameter captured by define_method' do
    result = statuses(<<~RUBY)
      def self.bind(value)
        define_method(:start) { take(value) }
      end
      bind(Callback.new)
    RUBY

    expect(result).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
  end

  it 'uses an aliased keyword capture when the generated parameter has the same name' do
    result = statuses(<<~RUBY, 'Consumer.new.start(Other.new)')
      def self.bind(value:)
        copy = value
        define_method(:start) { |value| take(copy) }
      end
      bind(value: Callback.new)
    RUBY

    expect(result).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
  end

  it 'forwards a captured argument when the enclosing method is also generated' do
    result = statuses(<<~RUBY)
      define_singleton_method(:bind) do |value|
        define_method(:start) { take(value) }
      end
      bind(Callback.new)
    RUBY

    expect(result).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
  end

  it 'converts the captured parameter passed directly as a block operand' do
    result = statuses(<<~RUBY)
      def self.bind(value)
        define_method(:start) { [1].map(&value) }
      end
      bind(Callback.new)
    RUBY

    expect(result).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
  end

  it 'preserves a captured source alongside forwarded keywords' do
    result = statuses(<<~RUBY)
      def named(value:, **) = take(value)
      def self.bind(value)
        define_method(:start) { |**options| named(value: value || nil, **options) }
      end
      bind(Callback.new)
    RUBY

    expect(result).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
  end

  it 'uses the generated positional parameter when it shadows the enclosing parameter' do
    result = statuses(<<~RUBY, 'Consumer.new.start(Other.new)')
      def self.bind(value)
        define_method(:start) { |value| take(value) }
      end
      bind(Callback.new)
    RUBY

    expect(result).to include('Callback#to_proc' => :unreachable)
    expect(result).not_to have_key('Other#to_proc')
  end

  it 'leaves the converter unused when only a dead method calls the generated method' do
    result = statuses(<<~RUBY, '')
      def self.bind(value)
        define_method(:start) { take(value) }
      end
      def self.unused = new.start
      bind(Callback.new)
    RUBY

    expect(result).to include('Callback#to_proc' => :unreachable, 'Consumer#start' => :unreachable)
  end

  ['argument = captured', 'argument: captured', 'first = captured, argument = first'].each do |parameters|
    it "uses a captured parameter for an omitted default in |#{parameters}|" do
      result = statuses(<<~RUBY)
        def self.bind(captured)
          define_method(:start) { |#{parameters}| take(argument) }
        end
        bind(Callback.new)
      RUBY
      expect(result).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
    end
  end

  it 'ignores the captured default when the caller supplies a keyword' do
    result = statuses(<<~RUBY, 'Consumer.new.start(argument: Other.new)')
      def self.bind(captured)
        define_method(:start) { |argument: captured| take(argument) }
      end
      bind(Callback.new)
    RUBY
    expect(result).to include('Callback#to_proc' => :unreachable)
    expect(result).not_to have_key('Other#to_proc')
  end
end
