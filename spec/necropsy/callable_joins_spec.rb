# frozen_string_literal: true

RSpec.describe 'conversions after invoking a conditionally selected lambda' do
  def candidates(operation, factory: false)
    definitions = <<~RUBY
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

  it 'keeps both converters unused when the selected lambda is never invoked' do
    ids = candidates('fn = ARGV.empty? ? -> { Left.new } : -> { Right.new }; Unused.new')

    expect(ids).to include('Left#to_s', 'Right#to_s')
    expect(ids).not_to include('Unused#to_s')
  end
end
