# frozen_string_literal: true

RSpec.describe 'Native zip argument coercion' do
  def analyze(expression, definitions, entry: 'bin/main.rb')
    with_project(files: { 'lib/items.rb' => definitions, entry => "require_relative '../lib/items'\n#{expression}\n" }) do |root|
      Necropsy.analyze(root: root).tap { |report| expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true) }
    end
  end

  def runtime_methods(report)
    report.graph.method_nodes.select { |node| report.reachability.runtime_paths.key?(node.graph_id) }.map(&:symbol_id)
  end

  def actionable_methods(report)
    report.actionable_candidates.map { |finding| finding.node.symbol_id }
  end

  [
    '[1].zip(Items.new)', '[].zip(Items.new)', '[1].zip(*[Items.new])',
    '(1..2).zip(Items.new)', '[1].lazy.zip(Items.new)', '[1].lazy.zip(Items.new).first',
    '[].lazy.zip(Items.new).first', '[1].lazy.zip(Items.new).take(0).force'
  ].each do |expression|
    it "checks for and uses private to_ary in #{expression}" do
      report = analyze(expression, <<~RUBY)
        class Items
          private def to_ary = [1]
          def each = yield(2)
          def to_enum(*) = super
          def respond_to_missing?(*) = super
        end
      RUBY

      expect(runtime_methods(report)).to include('Items#to_ary')
      expect(actionable_methods(report)).to include('Items#each', 'Items#to_enum', 'Items#respond_to_missing?')
    end
  end

  {
    '[1].zip(Items.new)' => %w[Items#each],
    '[].zip(Items.new)' => [],
    '(1..2).zip(Items.new)' => %w[Items#to_enum],
    '(2..1).zip(Items.new)' => %w[Items#to_enum],
    '[1].lazy.zip(Items.new)' => [],
    '[1].lazy.zip(Items.new).first' => %w[Items#to_enum],
    '[].lazy.zip(Items.new).first' => [],
    '[].lazy.zip(Items.new) { |row| row }' => %w[Items#to_enum]
  }.each do |expression, dispatch|
    it "activates the fallback at the right stage in #{expression}" do
      report = analyze(expression, <<~RUBY)
        class Items
          def to_ary = nil
          def each = yield(4)
          def to_enum(*) = nil
        end
      RUBY

      expect(runtime_methods(report).grep(/Items#/)).to match_array(['Items#to_ary', *dispatch])
      expect(actionable_methods(report).grep(/Items#/)).to match_array(%w[Items#each Items#to_enum] - dispatch)
    end
  end

  it 'enumerates earlier converted operands when a lazy zip falls back to iteration' do
    report = analyze('[1].lazy.zip(First.new, Second.new).first', <<~RUBY)
      class First
        def to_ary = [1]
        def to_enum = [1].to_enum
      end
      class Second
        def each = yield(2)
      end
    RUBY

    expect(runtime_methods(report)).to include('First#to_ary', 'First#to_enum', 'Second#each')
  end

  it 'keeps only plausible fallback recipients when the conversion return is unknown' do
    report = analyze('[1].lazy.zip(Items.new).first', <<~RUBY)
      class Items
        def to_ary = ENV['EMPTY'] ? nil : [1]
        def to_enum(*) = super
        def each = yield(4)
      end
      class Other
        def to_ary = nil
        def to_enum(*) = super
        def each = yield(4)
      end
      Other.new
    RUBY

    expect(runtime_methods(report).grep(/Items#/)).to eq(['Items#to_ary'])
    expect(actionable_methods(report)).not_to include('Items#to_enum', 'Items#each')
    expect(actionable_methods(report)).to include('Other#to_ary', 'Other#to_enum', 'Other#each')
  end

  it 'keeps availability hooks during lazy setup without claiming iteration' do
    report = analyze('[1].lazy.zip(Items.new)', <<~RUBY)
      class Items
        def respond_to?(*) = super
        def respond_to_missing?(*) = super
        def each = yield(4)
        def to_enum(*) = super
      end
    RUBY

    expect(runtime_methods(report)).to include('Items#respond_to?')
    expect(actionable_methods(report)).not_to include('Items#respond_to_missing?')
    expect(actionable_methods(report)).to include('Items#each', 'Items#to_enum')
  end

  it 'follows the singleton operand without reaching its instance methods' do
    report = analyze('(1..2).zip(Items)', <<~RUBY)
      class Items
        def self.each = yield(4)
        def each = yield(4)
      end
    RUBY

    expect(runtime_methods(report)).to include('Items.each')
    expect(actionable_methods(report)).to include('Items#each')
  end

  it 'does not convert an Array subclass or use coercion for an overridden zip' do
    definitions = <<~RUBY
      class Items < Array
        def to_ary = raise 'should not run'
        def each = raise 'should not run'
      end
      class Fake
        include Enumerable
        def zip(*) = nil
      end
    RUBY
    report = analyze('[1].zip(Items.new); Fake.new.zip(Items.new)', definitions)

    expect(actionable_methods(report)).to include('Items#to_ary', 'Items#each')
  end

  it 'uses the inherited Array zip even if the receiver has no rows' do
    report = analyze('Rows.new.zip(Items.new)', <<~RUBY)
      class Rows < Array
      end
      class Items
        def to_ary = [1]
      end
    RUBY

    expect(runtime_methods(report)).to include('Items#to_ary')
  end

  it 'respects the Enumerable override on Range while Array uses its own zip' do
    report = analyze('(1..2).zip(Items.new); [1].zip(Other.new)', <<~RUBY)
      module Enumerable
        def zip(*) = nil
      end
      class Items
        def to_ary = [1]
      end
      class Other
        def to_ary = [1]
      end
    RUBY

    expect(actionable_methods(report)).to include('Items#to_ary')
    expect(runtime_methods(report)).to include('Enumerable#zip', 'Other#to_ary')
  end

  it 'respects the arity of to_enum on lazy reads' do
    report = analyze('[1].lazy.zip(Items.new).first', <<~RUBY)
      class Items
        def each = yield(4)
        def to_enum(method) = super
      end
    RUBY

    expect(actionable_methods(report)).to include('Items#each', 'Items#to_enum')
  end

  it 'does not confuse the operand of a nested iterator with the iterator itself' do
    report = analyze('[1].zip(Items.new.map)', <<~RUBY)
      class Items
        include Enumerable
        def each = yield(4)
        def respond_to?(*) = super
        def to_ary = [1]
      end
    RUBY

    expect(runtime_methods(report)).to include('Items#each')
    expect(actionable_methods(report)).to include('Items#respond_to?', 'Items#to_ary')
  end

  it 'keeps conversion evidence in the test domain' do
    report = analyze('[].zip(Items.new)', 'class Items; private def to_ary = [1]; end', entry: 'spec/items_spec.rb')

    expect(report.findings.find { |finding| finding.node.symbol_id == 'Items#to_ary' }.classification).to eq(:test_only_reachable)
    expect(runtime_methods(report)).not_to include('Items#to_ary')
  end
end
