# frozen_string_literal: true

RSpec.describe 'conversions after local container writes' do
  def analyze(operation, methods: '')
    source = <<~RUBY
      class Callback
        private def to_proc = ->(item) { item }
      end
      class Other
        private def to_proc = ->(item) { item }
      end
      class Consumer
        def take(item) = [1].map(&item)
        def named(cb:, **options) = take(cb)
        #{methods}
        def start(cb, **opts)
          #{operation}
        end
      end
      Consumer.new.start(Callback.new)
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      report = Necropsy.analyze(root: root)
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      report.actionable_candidates.map { |finding| finding.node.symbol_id }
    end
  end

  [
    'a = [Other.new]; a[0] = cb; take(a.first)',
    'a = [Other.new]; copy = a; copy[0] = cb; take(a[0])',
    'a = [Other.new]; a[-1] = cb; take(a[-1])',
    'a = [Other.new, cb]; a.reverse!; take(a.first)',
    'a = [Other.new, cb]; a.rotate!; take(a.fetch(0))',
    'a = [Other.new]; a << cb; take(a.last)',
    'a = []; a.push(Other.new, cb); take(a.dig(1))',
    'a = [Other.new]; a.unshift(cb); take(a.first)',
    'a = [Other.new, cb]; a.shift; take(a.first)',
    'a = [cb, Other.new]; a.pop; take(a.last)',
    'a = [Other.new]; a.replace([cb]); take(*a)',
    'a = [Other.new]; a.concat([cb]); take(a.last)',
    'a = [Other.new, cb]; a.delete_at(0); take(a.first)',
    'a = [Other.new]; a.insert(0, cb); take(a.first)',
    'a = [Other.new]; copy = a; copy[0] = cb; take(*a)',
    'a = [Other.new]; a.clear; a << cb; take(*a)',
    'a = [Other.new]; a[0] = Other.new; a[0] = cb; take(a.last)',
    'a = [cb]; first = a.first; a[0] = Other.new; take(first)',
    'h = {}; h[:cb] = cb; take(h[:cb])',
    'h = {}; h.store(:cb, cb); take(h.fetch(:cb))',
    'h = {}; h.update(cb: cb); take(h.dig(:cb))',
    'h = {}; h["cb"] = cb; take(h.fetch("cb"))',
    'h = { cb: Other.new }; h[:cb] = cb; named(**h)',
    'h = { cb: Other.new }; copy = h; copy[:cb] = cb; named(**h)',
    'h = {}; h.store(:cb, cb); named(**h)',
    'h = { cb: Other.new }; h.update(cb: cb); named(**h)',
    'h = {}; h.merge!({ cb: cb }); named(**h)',
    'h = { cb: Other.new }; h.replace({ cb: cb }); named(**h)',
    'h = { other: Other.new }; h[:cb] = cb; named(**h, **opts)'
  ].each do |operation|
    it "selects the value in effect at #{operation}" do
      ids = analyze(operation)
      expect(ids).not_to include('Callback#to_proc')
      expect(ids).to include('Other#to_proc')
    end
  end

  [
    'a = [cb]; a[0] = Other.new; take(a.first)',
    'a = [cb]; a[0] = Other.new; take(*a)',
    'a = [cb]; a.clear; a << Other.new; take(a.first)',
    'a = [Other.new]; first = a.first; a[0] = cb; take(first)',
    'h = { cb: cb }; h[:cb] = Other.new; named(**h)',
    'h = {}; h[:cb] = cb; named(**h, cb: Other.new)',
    'h = { cb: cb }; h.clear; named(cb: Other.new, **h)',
    'h = { cb: cb }; h.delete(:cb); named(cb: Other.new, **h)',
    'h = { cb: Other.new }; h["cb"] = cb; named(**h)'
  ].each do |operation|
    it "leaves an unused callback removable in #{operation}" do
      expect(analyze(operation)).to include('Callback#to_proc')
    end
  end

  [
    'a = [Other.new]; a[0] = cb if ARGV.empty?; take(a.first)',
    'h = { cb: Other.new }; h[:cb] = cb if ARGV.empty?; named(**h)',
    'h = {}; h[:cb] = ARGV.empty? ? cb : Other.new; named(**h, **opts)'
  ].each do |operation|
    it "keeps both branches of #{operation}" do
      ids = analyze(operation)
      expect(ids).not_to include('Callback#to_proc')
      expect(ids).not_to include('Other#to_proc')
    end
  end

  [
    'h = {}; h[:cb] = Other.new; discard(h); receiver(**h)',
    'h = {}; h[:cb] = Other.new; discard(h); receiver(cb: cb, **h)',
    'h = {}; h[:cb] = Other.new; receiver(**h, **options)',
    'h = {}; h[:cb] = Other.new; receiver(**h, **options.dup)',
    'a = []; a.push(cb: Other.new); receiver(*a)',
    'a = []; a.unshift(cb: Other.new); receiver(*a)',
    'a = []; a.insert(0, cb: Other.new); receiver(*a)',
    'a = []; a << Other.new; discard(a); positional(*a)'
  ].each do |operation|
    it "retains the fallback after #{operation}" do
      methods = <<~RUBY
        def discard(values) = values.clear
        def options = { cb: Callback.new }
        def receiver(*args, cb: Callback.new) = take(cb)
        def positional(cb = Callback.new) = take(cb)
      RUBY
      expect(analyze(operation, methods: methods)).not_to include('Callback#to_proc')
    end
  end

  ['discard(a)', 'a.itself.clear', 'a.to_a.clear'].product(['**opts', '*tail']).each do |mutation, forwarded|
    it "keeps the original positions across #{mutation} before forwarding #{forwarded}" do
      methods = <<~RUBY
        def discard(values) = values.clear
        def accept(first, item, **rest) = take(item)
        def relay(cb, *tail, **opts)
          a = []
          a << Other.new
          #{mutation}
          a << Other.new
          accept(*a, cb, #{forwarded})
        end
      RUBY
      expect(analyze('relay(cb)', methods: methods)).not_to include('Callback#to_proc')
    end
  end

  [
    'h = {}; def h.clear = nil; h[:cb] = cb; h.clear; named(cb: Other.new, **h)',
    'h = {}; def h.delete(key) = nil; h[:cb] = cb; h.delete(:cb); named(cb: Other.new, **h)',
    'h = { cb: cb }; copy = h; def copy.clear = nil; h.clear; named(cb: Other.new, **h)',
    'h = { cb: cb }; h.define_singleton_method(:clear) {}; h.clear; named(cb: Other.new, **h)',
    'h = { cb: cb }; class << h; def clear = nil; end; h.clear; named(cb: Other.new, **h)',
    'a = [cb]; def a.clear = nil; a.clear; take(*a)',
    'a = [cb]; def a.reverse! = nil; a << Other.new; a.reverse!; take(a.first)'
  ].each do |operation|
    it "preserves the original container after an overridden mutation in #{operation}" do
      expect(analyze(operation)).not_to include('Callback#to_proc')
    end
  end

  it 'limits overridden methods to the receiver and its aliases' do
    operation = 'h = {}; def h.clear = nil; values = { cb: cb }; values.clear; named(cb: Other.new, **values)'
    expect(analyze(operation)).to include('Callback#to_proc')
  end

  [
    'a = [Other.new]; def a.reverse! = super; a.reverse!; a << cb; accept(*a)',
    'a = [Other.new]; def a.clear = nil; a.clear; a << cb; accept(*a)',
    'a = [Other.new]; def a.clear = nil; a.clear; a << cb; take(a[1])',
    'a = [Other.new]; def a.clear = super; a.clear; a << cb; take(a.last)',
    'a = [Other.new]; a.define_singleton_method(:pop) {}; a.pop; a << cb; take(a.last)',
    'h = {}; def h.clear = nil; h.clear; h[:cb] = cb; named(cb: h[:cb])',
    'h = {}; def h.store(*) = nil; h.store(:x, Other.new); h[:cb] = cb; named(**h)',
    'a = [Other.new]; a.clear if ARGV.empty?; a << cb; take(a.last)'
  ].each do |operation|
    it "continues tracking writes after the receiver branches in #{operation}" do
      expect(analyze(operation, methods: 'def accept(first, item) = take(item)')).not_to include('Callback#to_proc')
    end
  end
end
