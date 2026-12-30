# frozen_string_literal: true

RSpec.describe 'conversions of factory return values' do
  def analyze(body, expression)
    library = <<~RUBY
      class Callback
        private def to_proc = ->(x) { x }
        private def to_ary = []
        private def to_hash = {}
      end
      class Other
        private def to_proc = ->(x) { x }
        private def to_ary = []
        private def to_hash = {}
      end
      class Factory
        #{body}
      end
    RUBY
    main = <<~RUBY
      require_relative '../lib/factory'
      value = #{expression}
      [1].map(&value)
      Array(value)
      Hash(value)
    RUBY
    with_project(files: { 'lib/factory.rb' => library, 'bin/run.rb' => main }) do |root|
      report = Necropsy.analyze(root: root)
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      report.actionable_candidates.map { |finding| finding.node.symbol_id }
    end
  end

  def expect_conversions(ids)
    expect(ids & %w[Callback#to_proc Callback#to_ary Callback#to_hash]).to be_empty
    expect(ids).to include('Other#to_proc', 'Other#to_ary', 'Other#to_hash')
  end

  [
    'Factory.method(:build).call',
    'Factory.method(:build)[]',
    'Factory.public_method(:build).call',
    'Factory.new.method(:build).call',
    'Factory.instance_method(:build).bind(Factory.new).call',
    'Factory.instance_method(:build).bind_call(Factory.new)',
    'Factory.new.call',
    'Factory.call'
  ].each do |expression|
    it "uses the result of #{expression} for conversions" do
      ids = analyze(<<~RUBY, expression)
        def self.build = Callback.new
        def build = Callback.new
        def self.call = Callback.new
        def call = Callback.new
        def other = Other.new
      RUBY
      expect_conversions(ids)
    end
  end

  ['alias build original', 'alias_method :build, :original', 'alias first original; alias build first'].each do |declaration|
    it "uses the captured body for #{declaration} after redefinition" do
      ids = analyze(<<~RUBY, 'Factory.build')
        class << self
          def original = Callback.new
          #{declaration}
          def original = Other.new
        end
      RUBY
      expect_conversions(ids)
    end
  end

  [
    'def self.build = create; def self.create = Callback.new',
    'def self.build = wrap; def self.wrap = create; def self.create = Callback.new',
    'def self.build; value = create; discard; value; end; def self.create = Callback.new; def self.discard = Other.new',
    'def self.build = ARGV.empty? ? create : nil; def self.create = Callback.new',
    'def self.build = ARGV.empty? ? create : again; def self.again = build; def self.create = Callback.new',
    'class << self; def custom = create; alias build custom; def create = Callback.new; end'
  ].each do |body|
    it "follows returned calls in #{body}" do
      expect_conversions(analyze(body, 'Factory.build'))
    end
  end

  it 'terminates on recursive factory results without inventing a receiver' do
    ids = analyze('def self.build = again; def self.again = build', 'Factory.build')
    expect(ids).to include('Callback#to_proc', 'Other#to_proc')
  end

  [
    ['def self.build(value) = value', 'Factory.build(Callback.new)'],
    ['def self.build(value:) = value', 'Factory.build(value: Callback.new)'],
    ['def self.build(value = Callback.new) = value', 'Factory.build'],
    ['def self.build(value: Other.new) = value', 'Factory.build(value: Callback.new)'],
    ['def self.build(value, chosen = value) = chosen', 'Factory.send(:build, Callback.new)'],
    ['def self.build(*values) = values.last', 'Factory.build(Other.new, Callback.new)'],
    ['def self.build((_, value)) = value', 'Factory.build([Other.new, Callback.new])'],
    ['class << self; def pass(value) = value; alias build pass; end', 'Factory.build(Callback.new)'],
    ['def self.build(value) = value; def self.make = Callback.new', 'Factory.build(Factory.make)'],
    ['def self.build(value) = value', 'Factory.build(Factory.build(Callback.new))']
  ].each do |body, expression|
    it "converts the returned parameter of #{expression}" do
      expect_conversions(analyze(body, expression))
    end
  end

  it 'terminates when a returned argument refers to the same computation' do
    ids = analyze('def self.pass(arg) = arg; def self.build = pass(build)', 'Factory.build')
    expect(ids).to include('Callback#to_proc', 'Other#to_proc')
  end

  [
    ['[Callback.new, Other.new]', 'Factory.items.first'],
    ['[Other.new, Callback.new]', 'Factory.items.last'],
    ['[Other.new, Callback.new]', 'Factory.items[1]'],
    ['[Callback.new, Other.new]', 'Factory.items.fetch(-2)'],
    ['[Other.new, Callback.new]', 'Factory.items.at(1)'],
    ['{ skip: Other.new, use: Callback.new }', 'Factory.items[:use]'],
    ['{ use: Callback.new, skip: Other.new }', 'Factory.items.dig(:use)'],
    ['[Callback.new, Other.new]', 'Factory.select_item'],
    ['[Callback.new, Other.new]', 'Factory.pass(Factory.items.first)']
  ].each do |items, expression|
    it "uses just the element read by #{expression}" do
      expect_conversions(analyze(<<~RUBY, expression))
        def self.items = #{items}
        def self.select_item = items[0]
        def self.pass(value) = value
      RUBY
    end
  end

  ['Factory.items.first(1)', 'Factory.items[2]', 'Factory.items[:missing]', 'Factory.items[0, 1]'].each do |expression|
    it "does not infer an element as the result of #{expression}" do
      ids = analyze('def self.items = [Callback.new]', expression)
      expect(ids).to include('Callback#to_proc', 'Callback#to_ary', 'Callback#to_hash')
    end
  end

  it 'terminates on recursive element reads' do
    ids = analyze('def self.items = items.first', 'Factory.items.first')
    expect(ids).to include('Callback#to_proc', 'Other#to_proc')
  end

  it 'follows an overridden reader on a returned array' do
    ids = analyze(<<~RUBY, 'Factory.items.first')
      class ::Array
        def first = Callback.new
      end
      def self.items = [Other.new]
    RUBY
    expect(ids & %w[Callback#to_proc Callback#to_ary Callback#to_hash]).to be_empty
  end

  it 'ignores readers from unrelated classes when selecting a returned array element' do
    ids = analyze(<<~RUBY, 'Factory.items.first')
      def first = Other.new
      def self.items = [Callback.new]
    RUBY
    expect_conversions(ids)
  end
end
