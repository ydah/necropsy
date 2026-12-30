# frozen_string_literal: true

RSpec.describe 'conversions after writes through a nested container alias' do
  def analyze(operation)
    source = <<~RUBY
      class Original
        private def to_proc = ->(item) { item }
        private def to_str = 'original'
      end
      class Replacement
        private def to_proc = ->(item) { item }
        private def to_str = 'replacement'
      end
      #{operation}
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      report = Necropsy.analyze(root: root)
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      report.actionable_candidates.map { |finding| finding.node.symbol_id }
    end
  end

  [
    'outer = [[Original.new]]; alias_of_inner = outer[0]; alias_of_inner[0] = Replacement.new; String(outer[0][0])',
    'outer = { items: [Original.new] }; items = outer[:items]; items[0] = Replacement.new; String(outer[:items][0])',
    'outer = [{ "item" => Original.new }]; items = outer[0]; items["item"] = Replacement.new; String(outer[0]["item"])',
    'outer = [[Original.new]]; outer[0][0] = Replacement.new; String(outer[0][0])',
    'inner = [Original.new]; outer = [[inner], [inner]]; inner[0] = Replacement.new; String(outer[1][0][0])',
    'outer = [[Original.new]]; items = outer[0]; items[0] = Replacement.new; outer << []; String(outer[0][0])',
    'outer = []; outer << [Original.new]; items = outer.first; items[0] = Replacement.new; String(outer[0][0])',
    'outer = { items: [Original.new] }; items = outer[:items]; items[0] = Replacement.new; outer[:other] = nil; String(outer[:items][0])'
  ].each do |operation|
    it "selects the replacement in #{operation}" do
      candidates = analyze(operation)
      expect(candidates).not_to include('Replacement#to_str')
      expect(candidates).to include('Original#to_str')
    end
  end

  it 'retains a value read before an alias changes the nested container' do
    candidates = analyze(<<~RUBY)
      outer = { items: { item: Original.new } }
      items = outer[:items]
      before = items[:item]
      items[:item] = Replacement.new
      String(before)
      [1].map(&outer[:items][:item])
    RUBY
    expect(candidates).not_to include('Original#to_str', 'Replacement#to_proc')
    expect(candidates).to include('Replacement#to_str', 'Original#to_proc')
  end

  it 'keeps possible updates when the receiver is an alias of either nested container' do
    candidates = analyze(<<~RUBY)
      outer = [[Original.new], [Original.new]]
      items = ARGV.empty? ? outer[0] : outer[1]
      items[0] = Replacement.new
      String(outer[0][0])
    RUBY
    expect(candidates).not_to include('Original#to_str', 'Replacement#to_str')
  end

  it 'keeps both possible values when an alias changes the nested container in a branch' do
    candidates = analyze(<<~RUBY)
      outer = [[Original.new]]
      items = outer[0]
      items[0] = Replacement.new if ARGV.empty?
      String(outer[0][0])
    RUBY
    expect(candidates).not_to include('Original#to_str', 'Replacement#to_str')
  end

  [
    'class Array; def [](index) = [Replacement.new]; end; [[Original.new]][-1]',
    'class Hash; def [](index) = [Replacement.new]; end; { key: [Original.new] }[:key]',
    'rows = [[Original.new]]; def rows.first = [Replacement.new]; rows.first',
    'rows = [[Original.new]]; def rows.[](index) = [Replacement.new]; rows[-1]',
    'rows = { key: [Original.new] }; def rows.[](index) = [Replacement.new]; rows[:other] = nil; rows[:key]'
  ].each do |operation|
    it "does not narrow an overridden read in #{operation}" do
      candidates = analyze(<<~RUBY)
        class Original
          def run = :original
        end
        class Replacement
          def run = :replacement
        end
        result = (#{operation})
        result[0].run
      RUBY
      expect(candidates).not_to include('Replacement#run')
    end
  end
end
