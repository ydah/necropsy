# frozen_string_literal: true

RSpec.describe 'implicit string and symbol interpolation' do
  def analyze(source)
    with_project(files: { 'bin/run.rb' => source }, config: { cache: { enabled: false } }) do |root|
      Necropsy.analyze(root: root).tap { |report| expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true) }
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
end
