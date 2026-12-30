# frozen_string_literal: true

RSpec.describe 'Kernel String conversion' do
  def analyze(definitions, calls)
    files = { 'lib/types.rb' => definitions, 'bin/run.rb' => "require_relative '../lib/types'\n#{calls}\n" }
    with_project(files: files) do |root|
      Necropsy.analyze(root: root).tap { |report| expect_valid_analysis(report) }
    end
  end

  ['String(Value.new)', 'Kernel.String(Value.new)', 'send(:String, Value.new)', 'Kernel.public_send(:String, Value.new)',
   'value = Factory.build; String(value)', 'String(*[Value.new])'].each do |call|
    it "reaches the selected to_s for #{call}" do
      report = analyze(<<~RUBY, call)
        class Value
          private def to_s = 'value'
        end
        class Cold
          def to_s = 'cold'
          def to_str = 'cold'
        end
        class Factory
          def self.build = Value.new
        end
      RUBY

      expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Value#to_s').graph_id)
      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Cold#to_s', 'Cold#to_str')
    end
  end

  it 'retains receiver-specific conversions beyond the flow step budget' do
    calls = +<<~RUBY
      stringified = Stringified.new
      interpolated = Interpolated.new
      block = Block.new
      source = Source.new
      unused = Unused.new
      replaced = Replaced.new
      items = []
      update = ->(; stringified) { stringified = Unused.new; items[0] = stringified }
    RUBY
    calls << ("update.call\n" * 100)
    calls << <<~'RUBY'
      String(stringified)
      "#{interpolated}"
      [1].map(&block)
      [*source]
      { **source }
      first, rest = source
      for item in source; item; end
      replace = -> { replaced = Object.new }
      replace.call
      String(replaced)
      unused
    RUBY
    report = analyze(<<~RUBY, calls)
      class Stringified
        def to_s = 'stringified'
      end
      class Interpolated
        def to_s = 'interpolated'
      end
      class Block
        def to_proc = ->(value) { value }
      end
      class Source
        def to_a = []
        def to_hash = {}
        def to_ary = []
        def each = yield(1)
      end
      class Replaced
        def to_s = 'replaced'
      end
      class Unused
        def to_s = 'unused'
        def to_proc = ->(value) { value }
      end
    RUBY

    candidates = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(candidates).not_to include('Stringified#to_s', 'Interpolated#to_s', 'Block#to_proc')
    expect(candidates & %w[Source#to_a Source#to_hash Source#to_ary Source#each]).to be_empty
    expect(candidates).to include('Unused#to_s', 'Unused#to_proc', 'Replaced#to_s')
  end

  { "'value'" => false, '42' => false, 'nil' => true, "ARGV.empty? ? nil : 'value'" => true }.each do |result, fallback|
    it "models to_s reachability when to_str returns #{result}" do
      report = analyze(<<~RUBY, 'String(Value.new)')
        class Value
          private def to_str = #{result}
          def to_s = 'fallback'
        end
      RUBY

      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Value#to_str').graph_id)
      expect(ids.include?('Value#to_s')).to eq(!fallback)
    end
  end

  it 'retains the fallback when to_str has a conditional definition' do
    report = analyze(<<~RUBY, 'String(Value.new)')
      class Value
        def to_str = 'converted' if ARGV.empty?
        def to_s = 'fallback'
      end
    RUBY

    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Value#to_s')
  end

  it 'retains the fallback when an override can hide a wrong-arity to_str' do
    report = analyze(<<~RUBY, 'String(Value.new)')
      class Value
        def respond_to?(name, *) = name == :to_s
        def to_str(argument) = argument
        def to_s = 'fallback'
      end
    RUBY

    expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Value#respond_to?').graph_id)
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Value#to_s')
  end

  it 'bypasses converters for an existing string' do
    report = analyze(<<~RUBY, 'String(Value.new)')
      class Value < String
        def to_str = 'converted'
        def to_s = 'fallback'
      end
    RUBY

    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Value#to_str', 'Value#to_s')
  end

  it 'does not call to_s after a zero-argument to_str call would raise' do
    report = analyze(<<~RUBY, 'String(Value.new)')
      class Value
        def to_str(argument) = argument
        def to_s = 'fallback'
      end
    RUBY

    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Value#to_s')
  end

  ['Wrapper.new.call', 'Wrapper.call', 'Kernel.String(Value.new)'].each do |call|
    it "respects a String override in #{call}" do
      report = analyze(<<~RUBY, call)
        class Value
          def to_str = 'converted'
          def to_s = 'fallback'
        end
        class Wrapper
          def String(value) = value
          def call = String(Value.new)
          def self.String(value) = value
          def self.call = String(Value.new)
        end
        module Kernel
          def self.String(value) = value
        end
      RUBY

      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Value#to_str', 'Value#to_s')
    end
  end

  [
    "def to_str = 'converted' unless ARGV.empty?",
    "def to_str = 'converted'; remove_method :to_str",
    "def to_str = 'converted'; undef_method :to_str",
    "def to_str; [1].map { return nil }; 'converted'; end",
    "define_method(:to_str) { 'converted' } if ARGV.any?"
  ].each do |definition|
    it "retains the to_s fallback for #{definition}" do
      report = analyze(<<~RUBY, 'String(Value.new)')
        class Value
          #{definition}
          def to_s = 'fallback'
        end
      RUBY

      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Value#to_s')
    end
  end
end
