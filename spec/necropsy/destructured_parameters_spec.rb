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
        expect_valid_analysis(report)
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

  ['take(value)', 'named(value: value)'].each do |operation|
    it "uses a computed duplicate keyword default before #{operation}" do
      expect_only_callback(<<~RUBY)
        class Consumer
          def self.take(value) = [1].map(&value)
          def self.named(value:) = take(value)
          def self.run(_callback, (_callback, _), _callback: Callback.new, value: _callback) = #{operation}
        end
        Consumer.run(Other.new, [Other.new, nil])
      RUBY
    end

    it "retains the original binding when the duplicate keyword is supplied before #{operation}" do
      expect_only_callback(<<~RUBY)
        class Consumer
          def self.take(value) = [1].map(&value)
          def self.named(value:) = take(value)
          def self.run(_callback, (_callback, _), _callback: Other.new, value: _callback) = #{operation}
        end
        Consumer.run(Callback.new, [Other.new, nil], _callback: Other.new)
      RUBY
    end
  end

  it 'uses the computed default when keyword forwarding omits the duplicate' do
    expect_only_callback(<<~RUBY)
      class Consumer
        def self.take(value) = [1].map(&value)
        def self.run(_callback, (_callback, _), _callback: Callback.new, value: _callback) = take(value)
        def self.forward(**options) = run(Other.new, [Other.new, nil], **options)
      end
      Consumer.forward
    RUBY
  end

  it 'uses the destructured binding in the method body after the keyword default' do
    expect_only_callback(<<~RUBY)
      class Consumer
        def self.run(_callback, (_callback, _), _callback: Other.new, value: _callback) = [1].map(&_callback)
      end
      Consumer.run(Other.new, [Callback.new, nil])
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

  it 'bounds recursive projections while retaining a callback inside a nested input' do
    visits = 0
    allow_any_instance_of(Necropsy::Analyzers::Static::RTA).to receive(:block_operand).and_wrap_original do |method, *args, **kwargs|
      visits += 1
      raise 'excessive array projection' if visits > 256

      method.call(*args, **kwargs)
    end
    findings = statuses(analyze(<<~RUBY))
      class Consumer
        def self.run((a, b, c))
          [0].map(&a) if a.is_a?(Callback)
          run(a) if a.is_a?(Array)
          run(b) if b.is_a?(Array)
          run(c) if c.is_a?(Array)
        end
      end
      Consumer.run([nil, nil, [nil, nil, [Callback.new]]])
    RUBY

    expect(visits).to be_between(1, 256)
    expect(findings).not_to include('Callback#to_proc' => :unreachable)
    expect(findings).to include('Other#to_proc' => :unreachable)
  end

  [
    'items = [Other.new]; items[0] = Callback.new; value = items.first',
    'value = Other.new; 1.times { value = Callback.new }',
    'value = ARGV.empty? ? Callback.new : nil',
    'value = ARGV.empty? ? Callback.new : Other',
    'value = Consumer.build',
    'value = Consumer.method(:build).call'
  ].each do |assignment|
    it "retains the selected converter through an array after #{assignment}" do
      report = analyze(<<~RUBY)
        class Consumer
          def self.build = Callback.new
          def self.run((callback, _)) = take(value: callback)
          def self.take(value:) = [1].map(&value)
        end
        #{assignment}
        Consumer.run([value, Other.new])
      RUBY
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Callback#to_proc')
      expect(ids).to include('Other#to_proc') unless assignment.include?('1.times')
    end
  end

  [
    'run([callback, Other.new])',
    'run([build, Other.new])',
    'items = [Other.new, nil]; items[0] = callback; run(items)'
  ].each do |operation|
    it "follows #{operation} to a destructured position" do
      report = analyze(<<~RUBY)
        class Consumer
          def build = Callback.new
          def run((target, _)) = [1].map(&target)
          def forward(callback)
            #{operation}
          end
        end
        Consumer.new.forward(Callback.new)
      RUBY
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Callback#to_proc')
      expect(ids).to include('Other#to_proc')
    end
  end

  {
    'positional' => ['callback = build', 'Other.new'],
    'keyword' => ['callback: build', 'callback: Other.new']
  }.each do |kind, (parameter, override)|
    it "uses a factory result for an omitted #{kind} argument" do
      expect_only_callback(<<~RUBY)
        class Consumer
          def self.build = Callback.new
          def self.run((target, _)) = [1].map(&target)
          def self.forward(#{parameter}) = run([callback, nil])
        end
        Consumer.forward
      RUBY
    end

    it "does not use a factory default for a supplied #{kind} argument" do
      findings = statuses(analyze(<<~RUBY))
        class Consumer
          def self.build = Callback.new
          def self.run((target, _)) = [1].map(&target)
          def self.forward(#{parameter}) = run([callback, nil])
        end
        Consumer.forward(#{override})
      RUBY
      expect(findings).to include('Callback#to_proc' => :unreachable)
      expect(findings).not_to have_key('Other#to_proc')
    end
  end

  it 'uses a factory result from an omitted duplicate keyword' do
    expect_only_callback(<<~RUBY)
      class Consumer
        def self.build = Callback.new
        def self.forward(_callback, _callback: build, selected: _callback) = [1].map(&selected)
      end
      Consumer.forward(Other.new)
    RUBY
  end

  it 'uses the factory in an aliased module function default' do
    expect_only_callback(<<~RUBY)
      module Consumer
        def build = Other.new
        def self.build = Callback.new
        def self.run((target, _)) = [1].map(&target)

        module_function
        def forward(callback = build) = Consumer.run([callback, nil])

        class << self
          alias dispatch forward
        end
      end
      Consumer.dispatch
    RUBY
  end

  it 'follows a recursive factory default on a returned parameter' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.choose(callback: choose(callback: Callback.new)) = callback
      end
      [1].map(&Consumer.choose)
    RUBY
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).not_to include('Callback#to_proc')
    expect(ids).to include('Other#to_proc')
  end

  it 'projects the rest of a nested pattern onto a forwarded array' do
    expect_only_callback(<<~RUBY)
      class Consumer
        def run(((target, _), _)) = [1].map(&target)
        def forward(pair) = run([pair, Other.new])
      end
      Consumer.new.forward([Callback.new, Other.new])
    RUBY
  end

  it 'continues past reads and argument passing on a mixed array and hash' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run((target, _)) = [1].map(&target)
      end
      value = ARGV.empty? ? [Callback.new] : {}
      value[0]
      value.tap {}
      Consumer.run(value)
      Consumer.run([value, nil])
      Consumer.run([Callback.new, nil])
    RUBY
    expect(statuses(report)).not_to have_key('Callback#to_proc')
  end

  [
    ['_callback: Callback.new', '_callback', 'Other.new'],
    ['_callback: Callback.new, chosen: _callback', 'chosen', 'Other.new'],
    ['_callback: Other.new', '_callback', 'Callback.new, _callback: Other.new'],
    ['_callback: :unused, chosen: _callback', 'chosen', 'Callback.new'],
    ['chosen: _callback, _callback: Other.new', 'chosen', 'Callback.new']
  ].each do |keywords, local, arguments|
    it "resolves #{local} before or after #{keywords} with #{arguments}" do
      expect_only_callback(<<~RUBY)
        class Consumer
          def self.run(_callback, #{keywords}) = [1].map(&#{local})
        end
        Consumer.run(#{arguments})
      RUBY
    end
  end

  %w[_callback chosen].product(['Hash[_callback: Other.new]', 'Hash[]']).each do |local, options|
    it "retains both values for #{local} when the duplicate keyword could come from #{options}" do
      report = analyze(<<~RUBY)
        class Consumer
          def self.run(_callback, _callback: Other.new, chosen: _callback) = [1].map(&#{local})
        end
        options = #{options}
        Consumer.run(Callback.new, **options)
      RUBY
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Callback#to_proc', 'Other#to_proc')
    end
  end
end
