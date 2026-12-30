# frozen_string_literal: true

RSpec.describe 'Symbols passed as block arguments' do
  def analyze(body)
    source = <<~RUBY
      class Worker
        def convert = :converted
        def format = :formatted
        def <=>(other) = 0
        def compare(other) = 0
        def spare = :dead
      end

      #{body}
    RUBY
    with_project(files: { 'bin/run.rb' => source }, config: { cache: { enabled: false } }) do |root|
      Necropsy.analyze(root: root).tap { |report| expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true) }
    end
  end

  [
    ['[Worker.new].map(&:convert)', %w[convert]],
    ['name = :convert; copy = name; [Worker.new].map(&copy)', %w[convert]],
    ['name = ARGV.empty? ? :convert : :format; [Worker.new].map(&name)', %w[convert format]],
    ['name = :convert; name = :format; [Worker.new].map(&name)', %w[format]],
    ['name = "convert"; [Worker.new].map(&name)', []],
    ['name = :compare; [Worker.new, Worker.new].sort(&name)', %w[compare]],
    ['name = :convert; receiver = nil; receiver&.map(&name)', []]
  ].each do |source, names|
    it "records only the active symbol block references in #{source}" do
      report = analyze(source)

      actionable = report.actionable_candidates.map { |finding| finding.node.symbol_id }.grep(/^Worker#/)
      expect(actionable).to match_array((%w[convert format spare <=> compare] - names).map { |name| "Worker##{name}" })
    end
  end

  it 'retains a yielded target when super receives a local symbol' do
    report = analyze(<<~RUBY)
      class Parent
        def run = yield(Worker.new)
      end

      class Child < Parent
        def run
          name = :convert
          super(&name)
        end
      end

      Child.new.run
    RUBY

    actionable = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(actionable).to include('Worker#spare')
    expect(actionable).not_to include('Worker#convert')
  end

  ['class Symbol', 'Symbol.class_eval do'].each do |reopen|
    it "resolves a private Symbol conversion defined in #{reopen}" do
      report = analyze(<<~RUBY)
        #{reopen}
          private def to_proc = ->(worker) { worker.format }
        end

        class Other
          def to_proc = ->(*) {}
        end

        Other.new
        name = :convert
        [Worker.new].map(&name)
      RUBY

      actionable = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(actionable).to include('Other#to_proc', 'Worker#spare')
      expect(actionable).not_to include('Symbol#to_proc', 'Worker#format')
    end
  end

  it 'does not replace the native conversion with method_missing' do
    report = analyze(<<~RUBY)
      class Symbol
        def method_missing(*) = :missing
      end

      name = :convert
      [Worker.new].map(&name)
    RUBY

    actionable = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(actionable).to include('Symbol#method_missing')
    expect(actionable).not_to include('Worker#convert')
  end
end
