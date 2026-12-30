# frozen_string_literal: true

RSpec.describe 'writes to captured bindings in generated methods' do
  def converter_status(body, calls)
    with_project(files: { 'bin/run.rb' => <<~RUBY }) do |root|
      class Callback
        private def to_proc = ->(_value) { :callback }
      end
      class Consumer
        #{body}
      end
      #{calls}
    RUBY
      report = Necropsy.analyze(root: root)
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      report.findings.find { |finding| finding.node.symbol_id == 'Callback#to_proc' }&.classification
    end
  end

  it 'includes a write from an earlier invocation of the same method' do
    body = <<~RUBY
      callback = nil
      define_method(:run) do
        [1].map(&callback)
        callback = Callback.new
      end
    RUBY
    expect(converter_status(body, 'Consumer.new.run; Consumer.new.run')).to eq(:blocked)
  end

  it 'includes a write from a sibling method declared before the reader' do
    body = <<~RUBY
      callback = nil
      define_singleton_method(:set) { callback = Callback.new }
      define_singleton_method(:run) { [1].map(&callback) }
    RUBY
    expect(converter_status(body, 'Consumer.set; Consumer.run')).to eq(:blocked)
  end

  it 'includes a write through a container alias in a sibling declared later' do
    body = <<~RUBY
      callbacks = [nil]
      alias_callbacks = callbacks
      define_method(:run) { [1].map(&callbacks[0]) }
      define_method(:set) { alias_callbacks[0] = Callback.new }
    RUBY
    expect(converter_status(body, 'consumer = Consumer.new; consumer.run; consumer.set; consumer.run')).to eq(:blocked)
  end

  it 'keeps writes to shadowing parameters separate from captures' do
    body = <<~RUBY
      callback = nil
      define_method(:run) { [1].map(&callback) }
      define_method(:set) { |callback| callback = Callback.new }
    RUBY
    expect(converter_status(body, 'consumer = Consumer.new; consumer.set(nil); consumer.run')).to eq(:unreachable)
  end

  it 'keeps an uncalled writer as an uncertain input to a live reader' do
    body = <<~RUBY
      callback = nil
      define_method(:run) { [1].map(&callback) }
      define_method(:set) { callback = Callback.new }
    RUBY
    expect(converter_status(body, 'Consumer.new.run')).to eq(:blocked)
  end

  it 'preserves the enclosing value when declaring a writer' do
    body = <<~RUBY
      callback = Callback.new
      define_method(:clear) { callback = nil }
      [1].map(&callback)
    RUBY
    expect(converter_status(body, '')).to be_nil
  end

  it 'keeps an uncalled reader and writer unreachable' do
    body = <<~RUBY
      callback = nil
      define_method(:run) { [1].map(&callback) }
      define_method(:set) { callback = Callback.new }
    RUBY
    expect(converter_status(body, 'Consumer.new')).to eq(:unreachable)
  end
end
