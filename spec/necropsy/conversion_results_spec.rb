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
    'Factory.run(-> { Factory.build }.call)',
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

  it 'resolves fallback splats and conditional calls against each module function copy on both scans' do
    files = { 'bin/run.rb' => <<~RUBY }
      class Callback
        def to_proc = ->(v) { v }
      end
      class Other
        def to_proc = ->(v) { v }
      end
      module Factory
        def build = Other.new
        module_function
        def consume(x, cb) = [1].map(&cb)
        def run
          args = []
          args.itself << 1
          consume(*args, build)
          consume(1, ARGV.empty? ? build : nil)
        end
        def self.build = Callback.new
      end
      Factory.run
    RUBY
    with_project(files: files) do |root|
      2.times do
        report = Necropsy.analyze(root: root)
        expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
        expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Callback#to_proc')
        expect(report.reachability.runtime_paths).not_to have_key(report.graph.nodes.fetch('Other#to_proc').graph_id)
        calls = report.graph.call_sites.select { |site| site.message == 'consume' }
        expect(calls.size).to eq(4)
        calls.each do |call|
          arguments = call.metadata.fetch('unexpanded_positional_arguments', call.metadata)
          source = arguments.dig('argument_result_ids', '1')
          expect(Array(source).size).to eq(1)
          expect(report.graph.unique_call_site(Array(source).first).caller_id).to eq(call.caller_id)
        end
      end
    end
  end

  [
    ['*args', 'args[0] = Other.new; args.replace(list)', 'Other.new', 'cb'],
    ['*args', 'args.clear; args.push(*list)', 'Other.new', 'cb'],
    ['*args', 'args.concat(list)', 'Other.new', 'first, cb'],
    ['*args', 'args.unshift(*list)', 'Other.new', 'cb, last'],
    ['*args', 'args.replace([*list]); args.unshift(Other.new)', 'Other.new', 'first, cb'],
    ['*args', 'args.replace(other_list); args[0] = Callback.new', 'Other.new', 'cb'],
    ['*args', 'data = list; args.replace(data)', 'Other.new', 'cb'],
    ['**opts', 'opts[:cb] = Other.new; opts.update(options)', 'cb: Other.new', 'cb:'],
    ['**opts', 'opts.delete(:cb); opts.update(options)', 'cb: Other.new', 'cb:'],
    ['**opts', 'opts.merge!(options)', 'cb: Other.new', 'cb:'],
    ['**opts', 'opts[:cb] = Other.new; opts.replace({**options})', 'cb: Other.new', 'cb:'],
    ['**opts', 'opts[:cb] = Other.new; opts.replace(options)', 'cb: Other.new', 'cb:'],
    ['**opts', 'opts.merge!(other_options); opts[:cb] = Callback.new', 'cb: Other.new', 'cb:'],
    ['**opts', 'opts.merge!(other_options); opts.delete(:cb)', 'cb: Other.new', 'cb: Callback.new'],
    ['**opts', 'opts.merge!(other_options); opts.clear', 'cb: Other.new', 'cb: Callback.new'],
    ['**opts', 'opts.merge!(other_options); opts.merge!(options)', 'cb: Other.new', 'cb:'],
    ['**opts', 'opts.merge!({**other_options, cb: Callback.new})', 'cb: Other.new', 'cb:']
  ].each do |parameters, edit, call, sink|
    ['super', "super(#{parameters})"].each do |forwarding|
      it "binds #{edit} before #{forwarding} to the returned collection" do
        report = analyze(<<~RUBY, "Consumer.new.run(#{call})")
          class Receiver
            def run(#{sink}) = [1].map(&cb)
          end
          class Consumer < Receiver
            def list = [Callback.new]
            def other_list = [Other.new]
            def options = {cb: Callback.new}
            def other_options = {cb: Other.new}
            def run(#{parameters})
              #{edit}
              #{forwarding}
            end
          end
        RUBY
        expect_conversion(report)
      end
    end
  end

  [
    ['Factory.consume(ARGV.empty? ? Callback.new : Factory.klass)', 'to_proc'],
    ['Factory.consume((ARGV.empty? ? Factory.build : Factory.klass).itself)', 'to_proc'],
    ['Factory.consume(ARGV.empty? ? Factory.build : Factory.klass)', 'to_proc'],
    ['Factory.consume(ARGV.empty? ? Callback.new : Other)', 'to_proc'],
    ['Factory.consume(Factory.either)', 'to_proc'],
    ['[1].map(&Factory.either)', 'to_proc'],
    ['Array(ARGV.empty? ? Callback.new : Factory.klass)', 'to_ary'],
    ['Hash(ARGV.empty? ? Factory.klass : Callback.new)', 'to_hash']
  ].each do |call, conversion|
    it "keeps both class and instance receivers for #{call}" do
      report = analyze(<<~RUBY, call)
        class Other
          def self.to_proc = ->(x) { x }
          def self.to_ary = []
          def self.to_hash = {}
        end
        class Factory
          def self.build = Callback.new
          def self.klass = Other
          def self.either = ARGV.empty? ? Callback.new : Other
          def self.consume(value) = [1].map(&value)
        end
      RUBY
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include("Callback##{conversion}")
      expect(ids).not_to include("Other.#{conversion}")
      expect(ids).to include("Other##{conversion}")
    end
  end

  ['fn.call(list)', '->(x) { x }.call(list)', 'fn.call(items: list)'].each do |invocation|
    it "keeps the producer of a returned array separate from a later #{invocation}" do
      report = analyze(<<~RUBY, 'Factory.start(Other.new)')
        class Factory
          def self.produce = [Callback.new]
          def self.consume(v) = [1].map(&v)
          def self.start(*args)
            fn = ->(x) { x }
            list = produce
            args.replace(list)
            consume(*args)
            #{invocation}
          end
        end
      RUBY
      expect_conversion(report)
      report.graph.call_sites.each do |site|
        ids = site.metadata.fetch('argument_result_ids', {}).values.flatten
        expect(ids).not_to include(site.call_site_id)
      end
    end
  end

  it 'maps the fallback of a module function splat variant to the copied body' do
    report = analyze(<<~RUBY, 'Factory.start')
      module Factory
        module_function
        def build = Callback.new
        def other = Other.new
        def consume(value) = [1].map(&value)
        def start
          args = ARGV.empty? ? nil : [nil]
          consume(*args, ARGV.empty? ? build : other)
        end
      end
    RUBY
    calls = report.graph.call_sites.select { |call| call.message == 'consume' }
    expect(calls.size).to eq(2)
    calls.each do |call|
      variants = call.metadata.fetch('conversion_arguments')
      sources = variants.filter_map { |args| args.dig('unexpanded_positional_arguments', 'argument_result_ids', '1') }.flatten
      expect(sources).not_to be_empty
      expect(sources.map { |id| report.graph.unique_call_site(id).caller_id }.uniq).to eq([call.caller_id])
    end
  end

  ['fn.call(list); args.replace(list); consume(*args)', 'args.replace(fn.call(list)); consume(*args)',
   'fn.call(keys); opts.update(keys); named(**opts)'].each do |operation|
    it "retains a possible collection result after #{operation}" do
      report = analyze(<<~RUBY, 'Factory.start(Other.new, cb: Other.new)')
        class Factory
          def self.produce = [Callback.new]
          def self.options = {cb: Callback.new}
          def self.consume(v) = [1].map(&v)
          def self.named(cb:) = consume(cb)
          def self.start(*args, **opts)
            fn = ->(x) { x }
            list = produce
            keys = options
            #{operation}
          end
        end
      RUBY
      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Callback#to_proc')
    end
  end

  [
    'run(*items)', 'list = items; run(*list)', 'run(*empty, *items)', 'run(*empty, Callback.new)',
    'first(*items, Other.new)', 'last(Other.new, *items)', 'first(*items, *args)', 'last(*args, *items)',
    'named(**options)', 'keys = options; named(**keys)', 'named(cb: Other.new, **options)',
    'named(**opts, **options)', 'named(**options, **opts)', 'new(*items)', 'send(:run, *items)',
    'run(*Box.new)', 'named(**Box.new)', 'run(*[*items])', 'named(**{**options})'
  ].each do |operation|
    it "binds arguments expanded from a return value in #{operation}" do
      report = analyze(<<~RUBY, 'Factory.start(Other.new)')
        class Box
          def to_a = [Callback.new]
          def to_hash = { cb: Callback.new }
        end
        class Factory
          def initialize(cb) = [1].map(&cb)
          def self.items = [Callback.new]
          def self.options = { cb: Callback.new }
          def self.empty = []
          def self.run(cb) = [1].map(&cb)
          def self.first(cb, other) = run(cb)
          def self.last(other, cb) = run(cb)
          def self.named(cb:) = run(cb)
          def self.start(*args, **opts); #{operation}; end
        end
      RUBY
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Callback#to_proc')
      expect(ids).to include('Other#to_proc')
    end
  end

  ['run(*nil)', 'value = nil; run(*value)', 'run(*nil, Callback.new)'].each do |operation|
    it "uses a project-defined NilClass#to_a for #{operation}" do
      returned = operation.include?('Callback.new') ? '[]' : '[Callback.new]'
      report = analyze(<<~RUBY, 'Factory.start')
        class NilClass
          def to_a = #{returned}
        end
        class Factory
          def self.run(cb) = [1].map(&cb)
          def self.start; #{operation}; end
        end
      RUBY
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Callback#to_proc')
      expect(ids).not_to include('NilClass#to_a')
    end
  end

  it 'preserves a trailing callback when NilClass keeps the built-in splat behavior' do
    report = analyze(<<~RUBY, 'Factory.start')
      class NilClass
        def unrelated = true
      end
      class Factory
        def self.run(cb) = [1].map(&cb)
        def self.start = run(*nil, Callback.new)
      end
    RUBY
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).not_to include('Callback#to_proc')
    expect(ids).to include('NilClass#unrelated')
  end

  [
    'send(*command, Callback.new)', 'public_send(*complete)', '__send__(*complete)',
    'send(*Box.new, Callback.new)', 'send(*nil, Callback.new)', 'send(*string_command, Callback.new)',
    'names = command; send(*names, Callback.new)', 'send(*keyword_command, cb: Callback.new)',
    'send(*command, *arguments)', 'send(*command, input)', 'send(*last_command, Callback.new)'
  ].each do |operation|
    it "checks callback conversions through returned selectors in #{operation}" do
      report = analyze(<<~RUBY, 'Factory.start(Callback.new)')
        class NilClass
          def to_a = [:run]
        end
        class Box
          def to_a = [:run]
        end
        class Factory
          def self.command = [:run]
          def self.complete = [:run, Callback.new]
          def self.arguments = [Callback.new]
          def self.string_command = ['run']
          def self.keyword_command = [:named]
          def self.last_command = [:last, Other.new]
          def self.run(cb) = [1].map(&cb)
          def self.named(cb:) = run(cb)
          def self.last(first, cb) = run(cb)
          def self.start(input); #{operation}; end
        end
      RUBY
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Callback#to_proc')
      expect(ids).to include('Other#to_proc')
    end
  end

  ['ARGV.empty? ? Vacant : Two.new', 'ARGV.empty? ? Two.new : Vacant'].product(
    ['run(*value, cb)', 'named(cb: cb, **value)']
  ).each do |condition, operation|
    it "keeps distinct conversion results for #{condition} in #{operation}" do
      report = analyze(<<~RUBY, 'Factory.start(Callback.new)')
        class Vacant
          def self.to_a = [Other.new]
          def self.to_hash = {}
        end
        class Two
          def to_a = [Other.new, Other.new]
          def to_hash = { cb: Other.new }
        end
        class Factory
          def self.run(first, cb, *) = [1].map(&cb)
          def self.named(cb:) = [1].map(&cb)
          def self.start(cb)
            value = #{condition}
            #{operation}
          end
        end
      RUBY
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Callback#to_proc')
      expect(ids).not_to include('Other#to_proc')
    end
  end

  [
    'a = empty; a << Other.new; run(*a, cb)',
    'a = items; a.pop; run(*a, cb, **opts)',
    'a = empty; copy = a; copy.push(Other.new); run(*a, cb)',
    'a = items; discard(a); a << Other.new; run(*a, cb)',
    'a = items; a.to_a.pop; run(*a, cb)',
    'h = options; h.clear; named(**h)',
    'h = options; h[:cb] = cb; named(**h)',
    'h = options; discard(h); named(cb: cb, **h)',
    'h = options; h.to_h.clear; named(**h)',
    'named(**options, **map)',
    'named(**options, **opts.merge(cb: cb))'
  ].each do |operation|
    it "retains earlier bindings when a returned splat can change in #{operation}" do
      report = analyze(<<~RUBY, 'Factory.start(Callback.new, {cb: Callback.new})')
        class Factory
          def self.empty = []
          def self.items = [Other.new, Other.new]
          def self.options = { cb: Other.new }
          def self.discard(object) = object.clear
          def self.run(first, cb, **tail) = [1].map(&cb)
          def self.named(cb: Callback.new, **) = [1].map(&cb)
          def self.start(cb, map, **opts); #{operation}; end
        end
      RUBY
      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Callback#to_proc')
    end
  end

  it 'does not infer the default when a returned keyword hash reaches its call unchanged' do
    report = analyze(<<~RUBY, 'Factory.start')
      class Factory
        def self.options = { cb: Other.new }
        def self.named(cb: Callback.new) = [1].map(&cb)
        def self.start
          h = options
          named(**h)
        end
      end
    RUBY
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).to include('Callback#to_proc')
    expect(ids).not_to include('Other#to_proc')
  end

  ['**value', '**{**value}', '**{**{**value}}'].each do |splat|
    it "leaves the overwritten callback removable when both branches supply it through #{splat}" do
      report = analyze(<<~RUBY, 'Factory.start(Callback.new)')
        class Box
          def to_hash = { cb: Other.new }
        end
        class Factory
          def self.to_hash = { cb: Other.new }
          def self.named(cb:) = [1].map(&cb)
          def self.start(cb)
            value = ARGV.empty? ? Box.new : Factory
            named(cb: cb, #{splat})
          end
        end
      RUBY
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).to include('Callback#to_proc')
      expect(ids).not_to include('Other#to_proc')
    end
  end

  ['Factory.run(*Factory.items)', 'Factory.named(**Factory.options)'].each do |call|
    it "uses the aliased return value to expand #{call}" do
      report = analyze(<<~RUBY, call)
        class Factory
          class << self
            def values = [Callback.new]
            def keys = { value: Callback.new }
            alias items values
            alias_method :options, :keys
            def run(callback) = [1].map(&callback)
            def named(value:) = [1].map(&value)
          end
        end
      RUBY
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Callback#to_proc')
      expect(ids).to include('Other#to_proc')
    end
  end

  it 'expands a returned argument list from the called module function' do
    report = analyze(<<~RUBY, 'Factory.run(*Factory.build)')
      module Factory
        module_function
        def create = [Callback.new]
        def build = create
        def run(value) = [1].map(&value)
      end
    RUBY
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).not_to include('Callback#to_proc')
    expect(ids).to include('Other#to_proc')
  end
end
