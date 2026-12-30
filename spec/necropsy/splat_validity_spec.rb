# frozen_string_literal: true

RSpec.describe 'call validity with mutable splat arguments' do
  def analyze(source)
    callback = 'class Callback; def to_proc = ->(value) { value }; end'
    with_project(files: { 'bin/run.rb' => "#{callback}\n#{source}" }) do |root|
      Necropsy.analyze(root: root).tap do |report|
        expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      end
    end
  end

  [
    ['extra', 'args = []; args.itself << 1', '*args'],
    ['extra', 'args = []; change = -> { args << 1 }; change.call', '*[*args]'],
    ['extra', 'args = []; args.method(:push).call(1)', '*args'],
    ['extra', 'args = []; Consumer.add([args])', '*args'],
    ['extra:', 'args = {}; args.itself[:extra] = 1', '**args'],
    ['extra:', 'args = {}; Consumer.add_keywords([args])', '**{**args}']
  ].each do |parameter, mutation, splat|
    it "keeps the invoked callback with #{mutation} and #{splat}" do
      report = analyze(<<~RUBY)
        class Consumer
          def self.run(callback, #{parameter}) = [1].map(&callback)
          def self.add(nested) = nested.first << 1
          def self.add_keywords(nested) = nested.first[:extra] = 1
        end
        #{mutation}
        Consumer.run(Callback.new, #{splat})
      RUBY
      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Consumer.run', 'Callback#to_proc')
    end
  end

  it 'keeps a trailing explicit callback when an empty splat gains an argument' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(ignored, callback) = [1].map(&callback)
      end
      args = []
      args.itself << 1
      Consumer.run(*args, Callback.new)
    RUBY
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Callback#to_proc')
  end

  it 'keeps method arity checks for inline literals and explicit arguments' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(callback, extra) = [1].map(&callback)
      end
      Consumer.run(Callback.new, *[*[]]) rescue nil
      Consumer.run(Callback.new) rescue nil
    RUBY
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Callback#to_proc')
  end

  ['Callback.new', 'Factory.build'].each do |value|
    it "preserves a trailing constructor input from #{value}" do
      report = analyze(<<~RUBY)
        class Consumer
          def initialize(ignored, callback) = [1].map(&callback)
        end
        class Factory
          def self.build = Callback.new
        end
        args = []
        args.itself << 1
        Consumer.new(*args, #{value})
      RUBY
      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Callback#to_proc')
    end
  end

  it 'keeps a keyword default when the only argument is a splat of an initially empty array' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(extra, callback: Callback.new) = [1].map(&callback)
      end
      args = []
      args.itself << 1
      Consumer.run(*args)
    RUBY
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Callback#to_proc')
  end
end
