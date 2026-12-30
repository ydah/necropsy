# frozen_string_literal: true

RSpec.describe 'conversions of destructured method parameters' do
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

  def expect_only_callback(body)
    findings = statuses(analyze(body))
    expect(findings).not_to have_key('Callback#to_proc')
    expect(findings).to include('Other#to_proc' => :unreachable)
  end

  it 'uses the selected element for a direct block conversion' do
    expect_only_callback(<<~RUBY)
      class Consumer
        def run((ignored, callback)) = [1].map(&callback)
      end
      Consumer.new.run([Other.new, Callback.new])
    RUBY
  end

  it 'forwards a selected element from a generated method to a block consumer' do
    expect_only_callback(<<~RUBY)
      class Consumer
        def take(callback) = [1].map(&callback)

        define_method(:run) { |(callback, _)| take(callback) }
      end
      Consumer.new.run([Callback.new, Other.new])
    RUBY
  end

  it 'combines nested selections across methods after a rest parameter' do
    expect_only_callback(<<~RUBY)
      class Consumer
        def take((ignored, callback)) = [1].map(&callback)
        def run(*prefix, (unused, (arguments, nested))) = take(arguments)
      end
      input = [Other.new, [[Other.new, Callback.new], Other.new]]
      Consumer.new.run(nil, input)
    RUBY
  end

  it 'uses the suffix of an array when the pattern contains a rest' do
    expect_only_callback(<<~RUBY)
      class Consumer
        def run((ignored, *, callback)) = [1].map(&callback)
      end
      Consumer.new.run([Other.new, Other.new, Callback.new])
    RUBY
  end

  it 'does not shift elements from earlier bindings into an absent suffix' do
    report = analyze(<<~RUBY)
      class Consumer
        def run((ignored, *, other, callback)) = [1].map(&callback)
      end
      Consumer.new.run([Other.new, Callback.new])
    RUBY
    expect(statuses(report)).to include('Callback#to_proc' => :unreachable, 'Other#to_proc' => :unreachable)
  end

  it 'evaluates defaults before destructuring the argument' do
    report = analyze(<<~RUBY)
      class Consumer
        def run((callback, _), value = callback) = [1].map(&value)
      end
      Consumer.new.run([Callback.new, Other.new])
    RUBY
    expect(statuses(report)).to include('Callback#to_proc' => :unreachable, 'Other#to_proc' => :unreachable)
  end

  it 'preserves the ordinary binding with a duplicate name in a default' do
    expect_only_callback(<<~RUBY)
      class Consumer
        def run(_callback, (_callback, _), value = _callback) = [1].map(&value)
      end
      Consumer.new.run(Callback.new, [Other.new, nil])
    RUBY
  end

  it 'uses the last assignment to a repeated name in the pattern' do
    expect_only_callback(<<~RUBY)
      class Consumer
        def run((_callback, _callback)) = [1].map(&_callback)
      end
      Consumer.new.run([Other.new, Callback.new])
    RUBY
  end

  it 'uses a projected keyword fallback only when no override is forwarded' do
    expect_only_callback(<<~RUBY)
      class Consumer
        def take(callback:) = [1].map(&callback)
        def run((callback, _), **options) = take(callback: callback, **options)
      end
      Consumer.new.run([Callback.new, Other.new])
      Consumer.new.run([Other.new, Callback.new], callback: Callback.new)
    RUBY
  end
end
