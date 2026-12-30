# frozen_string_literal: true

RSpec.describe 'implicit conversions on method results' do
  def analyze(definitions, calls)
    library = <<~RUBY
      class Parent
        def self.build = new
      end
      class Callback < Parent
        private def to_proc = ->(v) { v }
        private def to_ary = [:item]
        private def to_hash = {}
      end
      class Other
        private def to_proc = ->(v) { v }
        private def to_ary = []
        private def to_hash = {}
      end
      #{definitions}
    RUBY
    files = { 'lib/items.rb' => library, 'bin/run.rb' => "require_relative '../lib/items'\n#{calls}\n" }
    with_project(files: files) do |root|
      Necropsy.analyze(root: root).tap { |report| expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true) }
    end
  end

  def expect_conversion(report, name = 'to_proc')
    expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch("Callback##{name}").graph_id)
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include("Other##{name}")
  end

  [
    '[1].map(&Factory.build)',
    'block = Factory.build; [1].map(&block)',
    '[1].map(&Factory.send(:build))',
    'Factory.run(Factory.build)',
    'Factory.start(Factory.build)',
    'Factory.send(:run, Factory.build)',
    'Factory.named(callback: Factory.build)',
    'block = Factory.build; Factory.named(callback: block)',
    'Factory.new(Factory.build)'
  ].each do |call|
    it "keeps the converted result for #{call}" do
      report = analyze(<<~RUBY, call)
        class Factory
          def self.build = Callback.new
          def self.run(value) = [1].map(&value)
          def self.start(...) = run(...)
          def self.named(callback:) = run(callback)
          def initialize(value) = [1].map(&value)
        end
        class Unrelated
          def self.build = Other.new
        end
      RUBY
      expect_conversion(report)
    end
  end

  it 'tracks an implicit call whose result is returned through a local' do
    report = analyze(<<~RUBY, 'Factory.new.run')
      class Factory
        def create
          product = Callback.new
          product
        end

        def run = [1].map(&create)
      end
    RUBY
    expect_conversion(report)
  end

  it 'uses the receiving subclass for a relative constructor' do
    report = analyze('', '[1].map(&Callback.build)')
    expect_conversion(report)
  end

  it 'does not activate a returned converter when its value is discarded or overwritten' do
    report = analyze(<<~RUBY, 'block = Factory.build; block = Callback.new; [1].map(&block)')
      class Factory
        def self.build = Other.new
      end
    RUBY
    expect_conversion(report)
  end

  { 'Array' => 'to_ary', 'Hash' => 'to_hash' }.each do |operation, method|
    ['new', 'self.new', 'Callback.new'].each do |body|
      it "resolves #{operation} for a factory returning #{body}" do
        report = analyze(<<~RUBY, "Kernel.#{operation}(Callback.build)")
          class Callback
            def self.build = #{body}
          end
        RUBY
        expect_conversion(report, method)
      end
    end

    it "links a local to its factory before #{operation}" do
      report = analyze(<<~RUBY, "value = Factory.build; #{operation}(value)")
        class Factory
          def self.build = Callback.new
        end
      RUBY
      expect_conversion(report, method)
    end
  end
end
