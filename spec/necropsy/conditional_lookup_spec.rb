# frozen_string_literal: true

RSpec.describe 'conditional method lookup' do
  def analyze(definitions, call)
    library = <<~RUBY
      class Original
        private def to_s = 'original'
      end
      class Fallback
        private def to_s = 'fallback'
      end
      class Replacement
        private def to_s = 'replacement'
      end
      #{definitions}
    RUBY
    files = { 'lib/owner.rb' => library, 'bin/run.rb' => "require_relative '../lib/owner'\nString(#{call})" }
    with_project(files: files) do |root|
      report = Necropsy.analyze(root: root)
      expect_valid_analysis(report)
      report.actionable_candidates.map { |candidate| candidate.node.symbol_id }
    end
  end

  [
    'def self.make = Replacement.new if ARGV.empty?',
    'def self.make(arg) = Replacement.new unless ARGV.empty?',
    'define_singleton_method(:make) { Replacement.new } if ARGV.empty?',
    'class << self; alias make alternate if ARGV.empty?; end'
  ].each do |override|
    it "looks up the nearest unconditional implementation below #{override}" do
      ids = analyze(<<~RUBY, 'Child.go')
        class Base
          def self.make = Original.new
          def self.go(value = make) = value
        end
        class Middle < Base
          def self.make = Fallback.new
        end
        class Child < Middle
          def self.alternate = Replacement.new
          #{override}
        end
      RUBY
      expect(ids).not_to include('Fallback#to_s')
      expect(ids).to include('Original#to_s')
    end
  end

  it 'keeps the inherited result behind multiple conditional singleton methods inside a constructor' do
    ids = analyze(<<~RUBY, 'Factory.owner.new')
      class Base
        def self.make = Original.new
        def self.new = make
      end
      class Middle < Base
        def self.make = Fallback.new if ARGV.size == 1
      end
      class Child < Middle
        def self.make = Replacement.new if ARGV.size == 2
      end
      class Factory
        def self.owner = Child
      end
    RUBY
    expect(ids & %w[Original#to_s Fallback#to_s Replacement#to_s]).to be_empty
  end

  it 'uses the actual instance when a generated method can be absent' do
    ids = analyze(<<~RUBY, 'Child.new.go')
      class Base
        def make = Fallback.new
        def go(value = make) = value
      end
      class Child < Base
        define_method(:make) { Replacement.new } if ARGV.empty?
      end
    RUBY
    expect(ids & %w[Fallback#to_s Replacement#to_s]).to be_empty
    expect(ids).to include('Original#to_s')
  end

  it 'uses an inherited missing-method handler when the local handler can be absent' do
    ids = analyze(<<~RUBY, 'Child.new.resolve')
      class Parent
        def method_missing(*) = Fallback.new
      end
      class Child < Parent
        def method_missing(*) = Replacement.new if ARGV.empty?
      end
    RUBY
    expect(ids & %w[Fallback#to_s Replacement#to_s Parent#method_missing Child#method_missing]).to be_empty
    expect(ids).to include('Original#to_s')
  end

  it 'can reach method_missing behind an optional method with no ancestor implementation' do
    ids = analyze(<<~RUBY, 'Child.new.resolve')
      class Parent
        def method_missing(*) = Fallback.new
      end
      class Child < Parent
        def resolve = Replacement.new if ARGV.empty?
      end
    RUBY
    expect(ids & %w[Fallback#to_s Replacement#to_s Parent#method_missing]).to be_empty
  end
end
