# frozen_string_literal: true

RSpec.describe 'conversions after invoking a literal lambda with a singleton method' do
  def analyze(operation, factory:)
    definitions = <<~RUBY
      class Original
        private def to_s = 'original'
      end
      class Replacement
        private def to_s = 'replacement'
      end
      class Unused
        private def to_s = 'unused'
      end
      module Factory
        def self.replacement = Replacement.new
        def self.unused = Unused.new
      end
    RUBY
    if factory
      definitions += "module Factory; def self.build; #{operation}; end; end\n"
      operation = 'Factory.build'
    end
    with_project(files: { 'lib/factory.rb' => definitions, 'bin/run.rb' => "require_relative '../lib/factory'\nString((#{operation}))\n" }) do |root|
      Necropsy.analyze(root: root).tap { |report| expect_valid_analysis(report) }
    end
  end

  calls = [
    ['def fn.call = Replacement.new', 'fn.call'],
    ['fn.define_singleton_method(:call) { Factory.replacement }', 'fn.call'],
    ['def fn.yield = Replacement.new', 'fn.yield'],
    ['def fn.[](index) = Replacement.new', 'fn[1]'],
    ['def fn.===(arg) = Replacement.new', 'fn === 1']
  ]
  ['lambda { Original.new }', '-> { Original.new }'].product(calls, [false, true]).each do |literal, (declaration, call), factory|
    it "preserves the converter for #{declaration} on #{literal} in #{factory ? 'a factory' : 'an entry point'}" do
      report = analyze("fn = #{literal}; #{declaration}; #{call}", factory: factory)
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).to include('Original#to_s', 'Unused#to_s')
      expect(ids).not_to include('Replacement#to_s')
    end
  end

  [
    ['def fn.call(value) = value', 'fn.call(Replacement.new)'],
    ['fn.define_singleton_method(:call) { |value| value }', 'fn.call(Replacement.new)'],
    ['value = Unused.new; fn.define_singleton_method(:call) { value }; value = Replacement.new', 'fn.call'],
    ['def fn.call(value = Replacement.new) = value', 'fn.call'],
    ['def fn.call(value = Unused.new) = value', 'fn.call(Replacement.new)'],
    ['def fn.call = (Replacement.new)', 'fn.call'],
    ['def fn.call; 1; Replacement.new; end', 'fn.call'],
    ['def fn.call; Factory.unused; Factory.replacement; end', 'fn.call']
  ].product([false, true]).each do |(declaration, call), factory|
    it "follows #{declaration} and #{call} in #{factory ? 'a factory' : 'an entry point'}" do
      report = analyze("fn = -> { Original.new }; #{declaration}; #{call}", factory: factory)
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).to include('Original#to_s', 'Unused#to_s')
      expect(ids).not_to include('Replacement#to_s')
    end
  end

  it 'leaves an override unused when a different selector runs the lambda' do
    report = analyze('fn = -> { Original.new }; def fn.call = Replacement.new; fn.yield', factory: false)
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).to include('Replacement#to_s', 'Unused#to_s')
    expect(ids).not_to include('Original#to_s')
  end

  it 'leaves an uninvoked override unused' do
    report = analyze('fn = lambda { Original.new }; def fn.call = Replacement.new; Original.new', factory: false)
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).to include('Replacement#to_s', 'Unused#to_s')
  end
  it 'keeps both results when the override is conditional' do
    report = analyze('fn = -> { Original.new }; def fn.call = Replacement.new if ARGV.any?; fn.call', factory: true)
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).to include('Unused#to_s')
    expect(ids).not_to include('Original#to_s', 'Replacement#to_s')
  end

  it 'does not apply an override inside an unused lambda' do
    report = analyze('fn = lambda { Original.new }; later = lambda { def fn.call = Replacement.new }; fn.call', factory: false)
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).to include('Replacement#to_s', 'Unused#to_s')
    expect(ids).not_to include('Original#to_s')
  end

  it 'uses the named factory when another module defines the same method' do
    report = analyze(<<~RUBY, factory: false)
      module OtherFactory
        def self.replacement = Unused.new
      end
      fn = -> { Original.new }
      fn.define_singleton_method(:call) { Factory.replacement }
      fn.call
    RUBY
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).to include('Unused#to_s')
    expect(ids).not_to include('Replacement#to_s')
  end

  it 'keeps the result from the last declaration when an alias is invoked repeatedly' do
    report = analyze(<<~RUBY, factory: true)
      fn = -> { Original.new }
      fn.define_singleton_method(:call) { Factory.unused }
      other = fn
      other.call
      fn.define_singleton_method(:call) { Factory.replacement }
      other.call
    RUBY
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).to include('Original#to_s', 'Unused#to_s')
    expect(ids).not_to include('Replacement#to_s')
  end

  it 'leaves a delegated converter unused until the lambda is invoked' do
    report = analyze('fn = -> { Original.new }; fn.define_singleton_method(:call) { Factory.replacement }; Original.new', factory: false)
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).to include('Replacement#to_s', 'Unused#to_s')
  end

  it 'keeps the native lambda body in a duplicate' do
    report = analyze('value = Original.new; fn = lambda { value }; def fn.call = Replacement.new; fn.dup.call', factory: false)
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).to include('Replacement#to_s', 'Unused#to_s')
    expect(ids).not_to include('Original#to_s')
  end

  it 'retains an override on a clone' do
    report = analyze('fn = -> { Original.new }; def fn.call = Replacement.new; fn.clone.call', factory: false)
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).to include('Original#to_s', 'Unused#to_s')
    expect(ids).not_to include('Replacement#to_s')
  end

  it 'follows a constructor defined by the application' do
    report = analyze(<<~RUBY, factory: false)
      class Wrapper
        def self.new = Replacement.new
      end
      fn = -> { Original.new }
      def fn.call = Wrapper.new
      fn.call
    RUBY
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).to include('Original#to_s', 'Unused#to_s')
    expect(ids).not_to include('Replacement#to_s')
  end

  %w[dup clone itself].each do |copy|
    it "honors an override that returns a different callable from #{copy}" do
      report = analyze("fn = -> { Original.new }; def fn.#{copy} = -> { Replacement.new }; fn.#{copy}.call", factory: false)
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).to include('Original#to_s', 'Unused#to_s')
      expect(ids).not_to include('Replacement#to_s')
    end
  end
end
