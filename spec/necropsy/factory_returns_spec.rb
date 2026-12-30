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
end
