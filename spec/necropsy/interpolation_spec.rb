# frozen_string_literal: true

RSpec.describe 'implicit string and symbol interpolation' do
  def analyze(source)
    with_project(files: { 'bin/run.rb' => source }, config: { cache: { enabled: false } }) do |root|
      Necropsy.analyze(root: root).tap { |report| expect_valid_analysis(report) }
    end
  end

  def runtime_methods(report)
    report.graph.method_nodes.select { |node| report.reachability.runtime_paths.key?(node.graph_id) }.map(&:symbol_id)
  end

  it 'calls private to_s on the instance and class receivers' do
    report = analyze(<<~'SOURCE')
      class Label
        private def to_s = 'instance'
        private def to_str = 'other conversion'

        class << self
          private def to_s = 'class'
        end
      end

      logging = "log #{Label.new}"
      event = :"on_#{Label}"
      [logging, event]
    SOURCE

    expect(runtime_methods(report)).to contain_exactly('Label#to_s', 'Label.to_s')
    expect(report.graph.call_sites).to include(
      have_attributes(
        message: 'to_s',
        receiver_name: 'Label',
        metadata: include('implicit_from' => 'interpolation', 'implicit_private_dispatch' => true)
      )
    )
  end

  it 'uses the last value of each interpolation and visits nested interpolation' do
    report = analyze(<<~'SOURCE')
      class Ignored
        def to_s = 'ignored'
      end

      class Label
        def to_s = 'label'
      end

      class Nested
        def to_s = 'nested'
      end

      "log #{Ignored.new; value = Label.new; 'assigned'} #{"nested #{Nested.new}"} #{(value)}"
    SOURCE

    expect(runtime_methods(report)).to contain_exactly('Label#to_s', 'Nested#to_s')
  end

  it 'uses known branch alternatives and skips native String objects' do
    report = analyze(<<~'SOURCE')
      class Label
        def to_s = 'label'
      end

      class NativeString < String
        def to_s = 'unused'
      end

      class Unrelated
        def to_s = 'unused'
      end

      value = ARGV.empty? ? Label.new : unknown_value
      "log #{value} #{NativeString.new('native')}"
    SOURCE

    expect(runtime_methods(report)).to contain_exactly('Label#to_s')
  end

  it 'keeps cold callers and skipped interpolations unreachable' do
    report = analyze(<<~'SOURCE')
      class Cold
        def to_s = 'cold'
      end

      class Skipped
        def to_s = 'skipped'
      end

      class Entry
        def self.cold = "#{Cold.new}"
        def self.active
          receiver = nil
          receiver&.call("#{Skipped.new}")
          "#{return Skipped.new} #{Skipped.new}"
        end
      end

      Entry.active
    SOURCE

    expect(runtime_methods(report)).to contain_exactly('Entry.active')
  end

  [
    'case 1; when 1, raise; 1; else; raise; end',
    'case 1; when 1, raise; 1; else; return 1; end',
    'raise(:value)'
  ].each do |expression|
    it "continues past #{expression} when execution can reach the next part" do
      override = 'def self.raise(value) = value' if expression == 'raise(:value)'
      report = analyze(<<~SOURCE)
        class Label
          #{override}
          def self.called = :active
          def to_s = 'label'
          def self.render
            "\#{#{expression}}\#{called}\#{Label.new}"
          end
        end
        Label.render
      SOURCE
      expect(runtime_methods(report)).to include('Label.called', 'Label#to_s')
    end
  end

  it 'stops before later parts after a native raise' do
    report = analyze(<<~'SOURCE')
      class Label
        def self.skipped = :unused
        def self.render = "#{raise 'error'}#{skipped}"
      end
      Label.render
    SOURCE
    expect(runtime_methods(report)).not_to include('Label.skipped')
  end

  ['Label.build', 'Label.method(:build).call', 'Label.forward'].each do |expression|
    it "uses the result of #{expression} in interpolated strings and symbols" do
      source = <<~'SOURCE'
        class Label
          private def to_s = 'label'
          private def to_str = 'unused'
          def self.build = new
          def self.forward = build
        end
        class Unused
          def to_s = 'unused'
        end
        label = EXPRESSION
        "#{label}"
        :"name_#{label}"
      SOURCE
      report = analyze(source.sub('EXPRESSION', expression))
      methods = runtime_methods(report)
      expect(methods).to include('Label#to_s')
      expect(methods).not_to include('Label#to_str', 'Unused#to_s')
    end
  end

  it 'preserves both conversions of a returned value used as a block and in a string' do
    report = analyze(<<~'SOURCE')
      class Label
        private def to_s = 'label'
        private def to_proc = ->(x) { x }
        def self.build = Label.new
      end
      label = Label.build
      [1].map(&label)
      "#{label}"
    SOURCE

    expect(runtime_methods(report)).to include('Label#to_s', 'Label#to_proc')
  end

  it 'does not invoke to_s on a returned String subclass' do
    report = analyze(<<~'SOURCE')
      class Label < String
        def to_s = 'label'
        def self.build = Label.new
      end
      "#{Label.build}"
    SOURCE

    expect(runtime_methods(report)).not_to include('Label#to_s')
  end

  [
    ['Label.new rescue Fallback.new', %w[Label Fallback]],
    ['begin Label.new; rescue; Fallback.new; end', %w[Label Fallback]],
    ['begin raise; rescue; Fallback.new; end', %w[Fallback]],
    ['begin Label.new; ensure; Cleanup.new; end', %w[Label]],
    ['begin Cleanup.new; rescue; Fallback.new; else; Label.new; ensure; Cleanup.new; end', %w[Label Fallback]]
  ].each do |expression, owners|
    it "tracks the value of #{expression} when interpolating" do
      report = analyze(<<~'SOURCE'.sub('EXPRESSION', expression))
        class Label
          private def to_s = 'label'
        end
        class Fallback
          private def to_s = 'fallback'
        end
        class Cleanup
          private def to_s = 'cleanup'
        end
        "#{(EXPRESSION)}"
      SOURCE

      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids & owners.map { |owner| "#{owner}#to_s" }).to be_empty
      expect(ids).to include('Cleanup#to_s')
    end
  end

  it 'keeps values assigned on either exit path through a rescue' do
    report = analyze(<<~'SOURCE')
      class Label
        private def to_s = 'label'
      end
      class Fallback
        private def to_s = 'fallback'
      end
      value = Label.new
      begin
        risky_call
      rescue StandardError
        value = Fallback.new
      end
      "#{value}"
    SOURCE
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).not_to include('Label#to_s', 'Fallback#to_s')
  end

  [
    'value = Initial.new; begin; value = Label.new; may_raise; value = Initial.new; rescue; end; String(value)',
    'items = [Initial.new]; begin; items[0] = Label.new; may_raise; items[0] = Initial.new; rescue; end; String(items[0])',
    'items = [Initial.new]; begin; items[0] = Label.new; raise; rescue; end; String(items[0])',
    'value = Initial.new; begin; value = Label.new; return; rescue; value = Initial.new; ensure; String(value); end',
    'value = Initial.new; begin; raise; rescue; value = Label.new; return; ensure; String(value); end',
    'value = Initial.new; begin; raise; rescue; value = Label.new; may_raise; value = Initial.new; ensure; String(value); end',
    'value = Initial.new; begin; nil; rescue; nil; else; value = Label.new; may_raise; value = Initial.new; ensure; String(value); end',
    'value = Initial.new; -> { begin; value = Label.new; may_raise; value = Initial.new; rescue; String(value); end }.call'
  ].each do |operation|
    it "retains values visible to rescue and ensure in #{operation}" do
      report = analyze(<<~RUBY)
        class Label
          private def to_s = 'label'
        end
        class Initial
          private def to_s = 'initial'
        end
        class Consumer
          def may_raise = raise
          def run
            #{operation}
          end
        end
        Consumer.new.run
      RUBY
      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Label#to_s')
    end
  end

  it 'tracks values visible to ensure before a call raises without a local rescue' do
    report = analyze(<<~RUBY)
      class Label
        private def to_s = 'label'
      end
      class Other
        private def to_s = 'other'
      end
      class Consumer
        def fail_it = raise
        def run
          value = Label.new
          fail_it
          value = Other.new
        ensure
          String(value)
        end
      end
      Consumer.new.run rescue nil
    RUBY
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Label#to_s')
  end

  it 'excludes writes inside a rescue region from a lambda that is never called' do
    report = analyze(<<~RUBY)
      class Label
        private def to_s = 'label'
      end
      value = nil
      begin
        change = -> { value = Label.new }
        raise
      rescue
        String(value)
      end
    RUBY
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Label#to_s')
  end

  [
    'raise DisplayError',
    'raise DisplayError.new',
    'raise DisplayError if ARGV.empty?',
    'begin; raise DisplayError; ensure; nil; end'
  ].each do |operation|
    it "tracks the rescued object from #{operation}" do
      report = analyze(<<~RUBY)
        class DisplayError < StandardError
          def to_s = 'message'
          def to_proc = ->(item) { item }
        end
        class OtherError < StandardError
          def to_s = 'unused'
        end
        begin
          #{operation}
        rescue StandardError => error
          String(error)
          [1].map(&error)
        end
      RUBY
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('DisplayError#to_s', 'DisplayError#to_proc')
      expect(ids).to include('OtherError#to_s')
    end
  end

  it 'keeps raises from uncalled lambdas out of the surrounding rescue' do
    report = analyze(<<~'RUBY')
      class DisplayError < StandardError
        def to_s = 'unused'
      end
      begin
        later = -> { raise DisplayError }
        raise 'other'
      rescue => error
        "#{error}"
      end
    RUBY
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('DisplayError#to_s')
  end
end
