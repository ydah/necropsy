# frozen_string_literal: true

RSpec.describe 'conversions after invoking a conditionally selected lambda' do
  def candidates(operation, factory: false, setup: '')
    definitions = <<~RUBY + setup
      class Left
        private def to_s = 'left'
      end
      class Right
        private def to_s = 'right'
      end
      class Unused
        private def to_s = 'unused'
      end
    RUBY
    if factory
      definitions += "module Factory; def self.build; #{operation}; end; end\n"
      operation = 'Factory.build'
    end
    files = { 'lib/factory.rb' => definitions, 'bin/run.rb' => "require_relative '../lib/factory'\nString((#{operation}))\n" }
    with_project(files: files) do |root|
      report = Necropsy.analyze(root: root)
      expect_valid_analysis(report)
      yield report if block_given?
      report.actionable_candidates.map { |finding| finding.node.symbol_id }
    end
  end

  it 'keeps each possible result through an alias of an arrow lambda' do
    ids = candidates('fn = ARGV.empty? ? -> { Left.new } : -> { Right.new }; chosen = fn; chosen.call') do |report|
      sites = report.graph.call_sites.select { |site| site.message == 'to_s' }
      expect(sites.map(&:receiver_name)).to contain_exactly('Left', 'Right')
      expect(sites).to all(have_attributes(metadata: include('possible_conversion' => true)))
    end

    expect(ids).to include('Unused#to_s')
    expect(ids).not_to include('Left#to_s', 'Right#to_s')
  end

  it 'reads a native lambda capture when a factory invokes the choice' do
    ids = candidates(<<~RUBY, factory: true)
      value = Unused.new
      fn = ARGV.empty? ? lambda { value } : lambda { Right.new }
      value = Left.new
      fn.call
    RUBY

    expect(ids).to include('Unused#to_s')
    expect(ids).not_to include('Left#to_s', 'Right#to_s')
  end

  it 'keeps the returned callable of a nested local factory through a copy' do
    ids = candidates(<<~RUBY)
      factory = -> { ARGV.empty? ? -> { Left.new } : -> { Right.new } }
      fn = factory.call.dup
      fn[]
    RUBY

    expect(ids).to include('Unused#to_s')
    expect(ids).not_to include('Left#to_s', 'Right#to_s')
  end

  it 'merges the written and unchanged states of a captured container' do
    ids = candidates(<<~RUBY)
      rows = [Left.new]
      fn = ARGV.empty? ? -> { rows[0] = Right.new } : -> { nil }
      fn.call
      rows.first
    RUBY

    expect(ids).to include('Unused#to_s')
    expect(ids).not_to include('Left#to_s', 'Right#to_s')
  end

  it 'retains writes from the choice inside an ordinary block' do
    ids = candidates(<<~RUBY)
      rows = [Left.new]
      fn = ARGV.empty? ? -> { rows[0] = Right.new } : -> { nil }
      1.times { fn.call }
      rows.first
    RUBY

    expect(ids).to include('Unused#to_s')
    expect(ids).not_to include('Left#to_s', 'Right#to_s')
  end

  it 'uses the same incoming capture for every alternative' do
    ids = candidates(<<~RUBY)
      rows = [Left.new]
      fn = ARGV.empty? ? -> { rows[0] = Right.new; nil } : -> { rows.first }
      fn.call
    RUBY

    expect(ids).to include('Unused#to_s', 'Right#to_s')
    expect(ids).not_to include('Left#to_s')
  end

  it 'keeps a capture available when another alternative may invalidate it' do
    ids = candidates(<<~RUBY)
      rows = [Left.new]
      fn = ARGV.empty? ? -> { rows.sort!; nil } : -> { rows.first }
      fn.call
    RUBY

    expect(ids).not_to include('Left#to_s')
    expect(ids).to include('Unused#to_s', 'Right#to_s')
  end

  [
    ['def fn.call = Unused.new; fn.call', %w[Unused]],
    ['fn.define_singleton_method(:call) { |value| value }; fn.call(Unused.new)', %w[Unused]],
    ['ref = fn; def ref.call = Unused.new; fn.call', %w[Unused]],
    ['ref = fn; def fn.call = Unused.new; ref.call', %w[Unused]],
    ['def fn.call = Unused.new; fn.itself.call', %w[Unused]],
    ['def fn.call = Unused.new; fn.clone.call', %w[Unused]],
    ['def fn.call = Unused.new; fn.dup.call', %w[Left Right]],
    ['copy = fn.clone; def fn.call = Unused.new; copy.call', %w[Left Right]],
    ['def fn.call = Unused.new; a.call', %w[Left Unused]],
    ['def fn.call = Unused.new; def a.call = Left.new; fn.call', %w[Left Unused]],
    ['def fn.call = Unused.new if ARGV.any?; fn.call', %w[Left Right Unused]],
    ['later = lambda { def fn.call = Unused.new }; fn.call', %w[Left Right]],
    ['later = lambda { fn.define_singleton_method(:call) { Unused.new } }; fn.call', %w[Left Right]],
    ['other = ARGV.any? ? a : b; def fn.call = Unused.new; other.call', %w[Left Right Unused]]
  ].each do |operation, converted|
    it "uses the possible conversion receivers after #{operation}" do
      ids = candidates("a = -> { Left.new }; b = -> { Right.new }; fn = ARGV.empty? ? a : b; #{operation}")
      expected = (%w[Left Right Unused] - converted).map { |name| "#{name}#to_s" }
      expect(ids.grep(/#to_s\z/)).to match_array(expected)
    end
  end

  [
    'while ARGV.any?; def fn.call = Right.new; break; end',
    'until ARGV.empty?; def fn.call = Right.new; break; end',
    'for x in ARGV; def fn.call = Right.new; end',
    'ARGV.first&.equal?(fn.define_singleton_method(:call) { Right.new })',
    'ARGV.first&.equal?(def fn.call = Right.new)',
    'ARGV.first&.equal?(ARGV.last&.equal?(def fn.call = Right.new))',
    'case ARGV; in [x]; def fn.call = Right.new; else; nil; end',
    'while ARGV.any?; fn.define_singleton_method(:call) { Right.new }; break; end'
  ].each do |control_flow|
    it "keeps both results after a possible declaration in #{control_flow}" do
      ids = candidates("fn = -> { Left.new }; #{control_flow}; fn.call")
      expect(ids.grep(/#to_s\z/)).to contain_exactly('Unused#to_s')
    end
  end

  [
    'fn = ->(value) { value }; def fn.clone = ->(_) { Right.new } if ARGV.any?; fn.clone.call(Left.new)',
    'fn = ->(value) { value }; def fn.dup = ->(_) { Right.new } if ARGV.any?; fn.dup.call(Left.new)',
    'fn = ->(value) { value }; def fn.itself = ->(_) { Right.new } if ARGV.any?; fn.itself.call(Left.new)',
    'fn = -> { -> { Left.new } }; def fn.call = -> { Right.new } if ARGV.any?; fn.call.call',
    'fn = -> { Left }; def fn.call = Right if ARGV.any?; fn.call.new'
  ].each do |operation|
    it "keeps the alternative conversion receivers after #{operation}" do
      ids = candidates(operation) do |report|
        sites = report.graph.call_sites.select { |site| site.message == 'to_s' }
        expect(sites.map(&:receiver_name)).to contain_exactly('Left', 'Right')
        expect(sites).to all(have_attributes(metadata: include('possible_conversion' => true)))
      end
      expect(ids.grep(/#to_s\z/)).to contain_exactly('Unused#to_s')
    end
  end

  it 'resolves a custom constructor when a lambda can return either class' do
    ids = candidates('fn = -> { Left }; def fn.call = Unused if ARGV.any?; fn.call.new',
                     setup: "class Unused; def self.new = Right.new; end\n")

    expect(ids.grep(/#to_s\z/)).to contain_exactly('Unused#to_s')
  end

  it 'keeps singleton and native results when an ordinary block may install the override' do
    ids = candidates(<<~RUBY)
      fn = ARGV.empty? ? -> { Left.new } : -> { Right.new }
      ARGV.each { fn.define_singleton_method(:call) { Unused.new } }
      fn.call
    RUBY

    expect(ids.grep(/#to_s\z/)).to be_empty
  end

  it 'uses the singleton result when an ordinary block calls the selected lambda' do
    ids = candidates(<<~RUBY)
      fn = ARGV.empty? ? -> { Left.new } : -> { Right.new }
      def fn.call = Right.new
      ARGV.each { String(fn.call) }
      Unused.new
    RUBY

    expect(ids.grep(/#to_s\z/)).to contain_exactly('Left#to_s')
  end

  it 'keeps a common result shared by more lambdas than the replay limit' do
    choices = (1..Necropsy::FlowInterpreter::MAX_ATOMS).map { |size| "when #{size} then -> { Left.new }" }.join('; ')
    ids = candidates("fn = case ARGV.size; #{choices}; else -> { Left.new }; end; fn.call")

    expect(ids.grep(/#to_s\z/)).to contain_exactly('Right#to_s', 'Unused#to_s')
  end

  it 'keeps both converters unused when the selected lambda is never invoked' do
    ids = candidates('fn = ARGV.empty? ? -> { Left.new } : -> { Right.new }; Unused.new')

    expect(ids).to include('Left#to_s', 'Right#to_s')
    expect(ids).not_to include('Unused#to_s')
  end

  it 'restores definite declarations after a conditional argument' do
    ids = candidates('fn = -> { Left.new }; ARGV.first&.equal?(def fn.call = Right.new); def fn.call = Unused.new; fn.call')

    expect(ids.grep(/#to_s\z/)).to contain_exactly('Left#to_s', 'Right#to_s')
  end
end
