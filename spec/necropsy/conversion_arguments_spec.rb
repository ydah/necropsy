# frozen_string_literal: true

RSpec.describe 'arguments that trigger implicit Ruby conversions' do
  def analyze(body)
    definitions = <<~RUBY
      class Callback
        private def to_proc = ->(value) { value }
      end
      class Other
        private def to_proc = ->(value) { value }
      end
    RUBY
    with_project(files: { 'bin/run.rb' => definitions + body }) do |root|
      Necropsy.analyze(root: root).tap do |report|
        expect_valid_analysis(report)
      end
    end
  end

  def statuses(report)
    report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
  end

  def expect_only_callback(report)
    expect(statuses(report)).not_to have_key('Callback#to_proc')
    expect(statuses(report)).to include('Other#to_proc' => :unreachable)
  end

  it 'passes typed arguments to the initializer' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def initialize(ignored, callback) = [1].map(&callback)
      end
      Consumer.new(Other.new, Callback.new)
    RUBY
  end

  it 'passes typed arguments to an explicit super' do
    expect_only_callback(analyze(<<~RUBY))
      class Parent
        def run(callback) = [1].map(&callback)
      end
      class Consumer < Parent
        def run = super(Callback.new)
      end
      Consumer.new.run
    RUBY
  end

  ['Consumer.run(*[Other.new, Callback.new])', 'list = [Other.new, Callback.new]; Consumer.send(:run, *list)'].each do |operation|
    it "uses the correct expanded positional argument in #{operation}" do
      expect_only_callback(analyze(<<~RUBY))
        class Consumer
          def self.run(first, second) = [1].map(&second)
        end
        #{operation}
      RUBY
    end
  end

  it 'keeps conversions conditional when the input may be nil' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(callback) = [1].map(&callback)
      end
      Consumer.run(ARGV.empty? ? Callback.new : nil)
    RUBY
    expect(statuses(report)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
  end

  it 'retains conditional and expanded operands of Kernel conversions' do
    report = analyze(<<~RUBY)
      class Values
        def to_ary = []
        def to_hash = {}
      end
      Array(*[Values.new])
      Hash(ARGV.empty? ? Values.new : nil)
    RUBY
    expect(statuses(report)).not_to have_key('Values#to_ary')
    expect(statuses(report)).to include('Values#to_hash' => :blocked)
  end

  [
    ['value = Callback.new', 'Consumer.run'],
    ['value = Other.new', 'Consumer.run(Callback.new)'],
    ['value = Callback.new', 'Consumer.run(*[])'],
    ['value:', 'Consumer.run(value: Callback.new)'],
    ['value: Callback.new', 'Consumer.run'],
    ['value: Other.new', 'Consumer.run(value: Callback.new)'],
    ['ignored, value:', 'Consumer.send(:run, Other.new, value: Callback.new)'],
    ['value = Callback.new, tail', 'Consumer.run(Other.new)'],
    ['ignored = Other.new, value', 'Consumer.run(Other.new, Callback.new)'],
    ['*others, value', 'Consumer.run(Other.new, Callback.new)']
  ].each do |parameters, call|
    it "binds #{parameters} when called as #{call}" do
      expect_only_callback(analyze(<<~RUBY))
        class Consumer
          def self.run(#{parameters}) = [1].map(&value)
        end
        #{call}
      RUBY
    end
  end

  ['value = make()', 'value: self.make', 'value = public_send(:make)', 'value = method(:make).call'].each do |parameter|
    it "uses the inherited call's receiver to evaluate #{parameter}" do
      expect_only_callback(analyze(<<~RUBY))
        class Base
          def self.make = Other.new
          def self.run(#{parameter}) = [1].map(&value)
        end
        class Consumer < Base
          def self.make = Callback.new
        end
        class Unused < Base
          def self.make = Other.new
        end
        Consumer.run
      RUBY
    end
  end

  it 'uses the inherited receiver through the default factory and its constructor' do
    expect_only_callback(analyze(<<~RUBY))
      class Base
        def self.owner = Other
        def self.make = owner().new
        def self.run(value = make()) = [1].map(&value)
      end
      class Consumer < Base
        def self.owner = Callback
      end
      Consumer.run
    RUBY
  end

  it 'uses the instance receiver of a factory nested inside an omitted default' do
    report = analyze(<<~RUBY)
      class Base
        def self.pass(value) = value
        def make = Other.new
        def run(value = Base.pass(make)) = [1].map(&value)
      end
      class Consumer < Base
        def make = Callback.new
      end
      Consumer.new.run
    RUBY
    expect(statuses(report)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
  end

  it 'uses the explicit operand of an inherited call with a default factory' do
    expect_only_callback(analyze(<<~RUBY))
      class Base
        def self.make = Other.new
        def self.run(value = make()) = [1].map(&value)
      end
      class Consumer < Base
        def self.make = Other.new
      end
      Consumer.run(Callback.new)
    RUBY
  end

  it 'forwards keyword arguments to initialize and keeps overrides separate from defaults' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def initialize(value: Other.new) = [1].map(&value)
      end
      Consumer.new(value: Callback.new)
    RUBY
  end

  it 'does not use default conversions when nil was passed explicitly' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(a = Callback.new, b: Other.new)
          [1].map(&a)
          [1].map(&b)
        end
      end
      Consumer.run(nil, b: nil)
    RUBY
    expect(statuses(report)).to include('Callback#to_proc' => :unreachable, 'Other#to_proc' => :unreachable)
  end

  it 'keeps distinct callback evidence for two keyword slots, including a cache hit' do
    source = <<~RUBY
      class First; def to_proc = ->(value) { value }; end
      class Second; def to_proc = ->(value) { value }; end
      class Consumer
        def self.run(a:, b: Second.new)
          [1].map(&a)
          [1].map(&b)
        end
      end
      Consumer.run(a: First.new)
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      reports = Array.new(2) { Necropsy.analyze(root: root, profile: true) }
      expect(reports.map { |report| report.performance_profile['scan_cache_status'] }).to eq(%w[miss hit])
      reports.each do |report|
        expect(report.findings).to be_empty
        calls = report.graph.call_sites.select { |site| site.message == 'to_proc' }
        expect(calls.map(&:receiver_name)).to contain_exactly('First', 'Second')
        expect(calls.map(&:call_site_id).uniq.size).to eq(2)
        expect_valid_analysis(report)
      end
    end
  end

  it 'keeps binding metadata independent across uses of an optional parameter' do
    source = <<~RUBY
      class Callback; end
      class Consumer
        def self.run(leading, callback = Callback.new, *rest, last, options: [Callback.new])
          copy = callback
          callback = leading
          converter = ARGV.empty? ? copy : nil
          [1].map(&converter)
          [1].map(&copy)
          relay(copy, last, options: options)
          relay(copy, last, options: options)
        end
      end
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      scan = scan_project(root)
      definition = scan.nodes.find { |node| node.symbol_id == 'Consumer.run' }
      conversions = scan.method_signatures.fetch(definition.graph_id).fetch('block_conversions')
      expect(conversions).to contain_exactly(
        a_hash_including('position' => 1, 'trailing' => 1, 'possible' => true),
        match('position' => 1, 'trailing' => 1, 'default' => a_hash_including('values' => ['Callback']))
      )

      relays = scan.call_sites.select { |site| site.message == 'relay' }
      first, second = relays.map { |site| site.metadata.fetch('forwarded_parameters') }
      expect(first).to eq(second)
      expect(first).to match(
        '0' => a_hash_including('position' => 1, 'trailing' => 1, 'default' => a_hash_including('values' => ['Callback'])),
        '1' => { 'position' => -1 },
        'options' => a_hash_including('position' => 'options', 'default' => a_hash_including('kind' => 'container'))
      )
      first.fetch('options').fetch('default').fetch('summary').clear
      expect(second.fetch('options').fetch('default').fetch('summary')).not_to be_empty
    end
  end

  it 'keeps keyword conversion in a test on the test path' do
    with_project(files: {
                   'lib/consumer.rb' => <<~RUBY,
                     class Callback; def to_proc = ->(x) { x }; end
                     class Consumer; def self.run(value:) = [1].map(&value); end
                   RUBY
                   'spec/run_spec.rb' => 'Consumer.run(value: Callback.new)'
                 }) do |root|
      expect(statuses(Necropsy.analyze(root: root))).to include('Callback#to_proc' => :test_only_reachable)
    end
  end

  it 'keeps the original parameter through local copies and a later reassignment' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def self.run(first, value:)
          copy = value
          value = first
          again = copy
          [1].map(&again)
        end
      end
      Consumer.run(Other.new, value: Callback.new)
    RUBY
  end

  it 'distinguishes a captured converter from a shadowing block parameter' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(value, other)
          1.times { [1].map(&value) }
          [nil].each { |other| [1].map(&other) }
        end
      end
      Consumer.run(Callback.new, Other.new)
    RUBY
    expect_only_callback(report)
  end

  it 'uses parameters of a defined method' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        define_method(:run) { |value| [1].map(&value) }
      end
      Consumer.new.run(Callback.new)
    RUBY
  end

  it 'keeps a possible converter after joining a parameter and nil' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(value)
          converter = ARGV.empty? ? value : nil
          [1].map(&converter)
        end
      end
      Consumer.run(Callback.new)
    RUBY
    expect(statuses(report)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
  end

  [
    'receiver.method(:run).call(Callback.new)',
    'receiver.public_method(:run)[Callback.new]',
    'Consumer.instance_method(:run).bind(receiver).call(Callback.new)',
    'Consumer.instance_method(:run).bind_call(receiver, Callback.new)'
  ].each do |invocation|
    it "finds the effective converter in #{invocation}" do
      expect_only_callback(analyze(<<~RUBY))
        class Consumer
          def run(value) = [1].map(&value)
        end
        receiver = Consumer.new
        #{invocation}
      RUBY
    end
  end

  it 'distinguishes getting a Method from invoking one with a default operand' do
    report = analyze(<<~RUBY)
      class Consumer
        def run(value = Callback.new) = [1].map(&value)
      end
      Consumer.new.method(:run)
    RUBY
    expect(statuses(report)).to include('Callback#to_proc' => :unreachable)
  end

  it 'propagates a conversion through chained aliases of the original definition' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def run(value) = [1].map(&value)
        alias first run
        alias_method :second, :first
        def run(value) = :replacement
      end
      Consumer.new.second(Callback.new)
      Consumer.new.run(Other.new)
    RUBY
  end

  it 'follows implicit argument forwarding through super' do
    expect_only_callback(analyze(<<~RUBY))
      class Parent
        def run(value) = [1].map(&value)
      end
      class Consumer < Parent
        def run(value) = super
      end
      Consumer.new.run(Callback.new)
    RUBY
  end

  it 'keeps an earlier converter when a replacement is conditional' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def run(value) = [1].map(&value)
        if ARGV.any?
          def run(value) = :replacement
        end
      end
      Consumer.new.run(Callback.new)
    RUBY
  end

  it 'keeps the implementation captured by a Method before redefinition' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def run(value) = [1].map(&value)
      end
      saved = Consumer.new.method(:run)
      class Consumer
        def run(value) = :replacement
      end
      saved.call(Callback.new)
      Consumer.new.run(Other.new)
    RUBY
  end

  it 'follows a local alias through nested wrappers and a reflected send' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def run(value) = [1].map(&value)
        def first(value) = send(:run, value)
        def second(ignore, input)
          copy = input
          first(copy)
        end
      end
      Consumer.new.second(Other.new, Callback.new)
    RUBY
  end

  it 'translates keywords and swapped positional arguments at each method boundary' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def self.run(value:) = [1].map(&value)
        def self.middle(value, other) = run(value: other)
        def self.start(a:, b:) = middle(b, a)
      end
      Consumer.start(a: Callback.new, b: Other.new)
    RUBY
  end

  it 'stops at a reassignment or a different receiver with the same method name' do
    report = analyze(<<~RUBY)
      class Runner
        def self.run(x) = nil
      end
      class Consumer
        def self.run(x) = [1].map(&x)
        def self.start(x)
          Runner.run(x)
          x = Other.new
          run(x)
        end
      end
      Consumer.start(Callback.new)
    RUBY
    expect(statuses(report)).to include('Callback#to_proc' => :unreachable)
    expect(statuses(report)).not_to have_key('Other#to_proc')
  end

  it 'uses the default in the caller when forwarding a missing value' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def run(value = Other.new) = [1].map(&value)
        def start(input = Callback.new) = run(input)
      end
      Consumer.new.start
    RUBY
  end

  it 'handles recursive forwarding once at each input position' do
    report = analyze(<<~RUBY)
      class Consumer
        def run(value) = [1].map(&value)
        def start(value, ready = false)
          return start(value, true) unless ready
          run(value)
          run(value)
        end
      end
      Consumer.new.start(Callback.new)
    RUBY
    expect_only_callback(report)
    expect(report.graph.call_sites.count { |site| site.message == 'to_proc' }).to eq(1)
  end

  it 'passes inputs through explicit super and an alias in a subclass' do
    expect_only_callback(analyze(<<~RUBY))
      class Parent
        def run(value) = [1].map(&value)
      end
      class Consumer < Parent
        def run(value) = super(value)
        alias start run
      end
      Consumer.new.start(Callback.new)
    RUBY
  end

  it 'leaves a conversion behind an uncalled class method in the removal queue' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(value) = [1].map(&value)
        def self.start(value) = run(value)
        def self.unused = start(Callback.new)
      end
    RUBY
    expect(statuses(report)).to include('Consumer.unused' => :unreachable, 'Callback#to_proc' => :unreachable)
  end

  [
    'Consumer.run(**{callback: Callback.new})',
    'kw = {callback: Callback.new}; Consumer.run(**kw)',
    'kw = {callback: Callback.new}; Consumer.run(callback: Other.new, **kw)',
    'kw = {callback: Other.new}; Consumer.run(**kw, callback: Callback.new)',
    'Consumer.send(:run, **{**{callback: Callback.new}})'
  ].each do |call|
    it "keeps the final symbol key from #{call}" do
      expect_only_callback(analyze(<<~RUBY))
        class Consumer
          def self.run(callback: Other.new) = [1].map(&callback)
        end
        #{call}
      RUBY
    end
  end

  it 'passes explicit nil in expanded keywords without invoking the default' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(callback: Callback.new) = [1].map(&callback)
      end
      Consumer.run(**{callback: nil})
    RUBY
    expect(statuses(report)).to include('Callback#to_proc' => :unreachable)
  end

  it 'keeps string keys distinct from symbol parameters' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def self.run(callback: Callback.new, **rest) = [1].map(&callback)
      end
      Consumer.run(**{"callback" => Other.new})
    RUBY
  end

  it 'traces a parameter wrapped in an expanded local hash' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def self.run(callback:) = [1].map(&callback)
        def self.start(value)
          keywords = {callback: value}
          run(**keywords)
        end
      end
      Consumer.start(Callback.new)
    RUBY
  end

  it 'does not expand stale contents of a mutated keyword hash' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(callback:) = [1].map(&callback)
      end
      kw = {callback: Other.new}
      kw[:callback] = nil
      Consumer.run(**kw)
    RUBY
    expect(statuses(report)).to include('Other#to_proc' => :unreachable)
  end

  [
    ['value', '...', 'run(...)', 'Callback.new'],
    ['value', '*args', 'run(*args)', 'Callback.new'],
    ['value', '*', 'run(*)', 'Callback.new'],
    ['value', '...', 'send(:run, ...)', 'Callback.new'],
    ['value', '...', 'Consumer.instance_method(:run).bind_call(self, ...)', 'Callback.new'],
    ['value', 'ignored, ...', 'run(...)', 'Other.new, Callback.new'],
    ['ignored, value', '...', 'run(Other.new, ...)', 'Callback.new'],
    ['*ignored, value', '*args, tail', 'run(*args)', 'Callback.new, Other.new'],
    ['value = Callback.new', '*args', 'run(*args)', ''],
    ['value = Other.new', '*args', 'run(*args)', 'Callback.new'],
    ['value:', '...', 'run(...)', 'value: Callback.new'],
    ['value:', '**', 'run(**)', 'value: Callback.new'],
    ['value:', '**opts', 'run(**opts)', 'value: Callback.new'],
    ['value:', '**opts', 'run(value: Other.new, **opts)', 'value: Callback.new'],
    ['value:', '**opts', 'run(**opts, value: Callback.new)', 'value: Other.new'],
    ['value: Callback.new', 'value:, **opts', 'run(**opts)', 'value: Other.new'],
    ['value: Other.new', '**opts', 'run(**opts)', 'value: Callback.new'],
    ['value', '*args', 'copy = args; run(*copy)', 'Callback.new'],
    ['value', '*args', 'args = [Callback.new]; run(*args)', 'Other.new'],
    ['value', '*args', '[[Callback.new]].each { |args| run(*args) }', 'Other.new']
  ].each do |parameters, relay, dispatch, arguments|
    it "binds #{parameters} via #{relay} and #{dispatch} with (#{arguments})" do
      expect_only_callback(analyze(<<~RUBY))
        class Consumer
          def run(#{parameters}) = [1].map(&value)
          def start(#{relay})
            #{dispatch}
          end
        end
        Consumer.new.start(#{arguments})
      RUBY
    end
  end

  it 'does not activate a keyword default overridden by forwarded nil' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(value: Callback.new) = [1].map(&value)
        def self.start(**opts) = run(**opts)
      end
      Consumer.start(value: nil)
    RUBY
    expect(statuses(report)).to include('Callback#to_proc' => :unreachable)
  end

  it 'follows forwarding across a constructor' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def initialize(value) = [1].map(&value)
        def self.build(...) = new(...)
      end
      Consumer.build(Callback.new)
    RUBY
  end

  it 'terminates a recursive forwarding chain that drops parameters' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def self.run(value) = [1].map(&value)
        def self.start(first, ...)
          return start(...) if first == :skip

          run(...)
        end
      end
      Consumer.start(:skip, :ok, Callback.new)
    RUBY
  end

  it 'uses a leading argument for a required post parameter when forwarding an empty array' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def self.run(*others, value) = [1].map(&value)
        def self.start(*args) = run(Callback.new, *args)
      end
      Consumer.start
    RUBY
  end

  it 'does not convert a trailing literal if every direct call forwards too many arguments' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(other, value) = [1].map(&value)
        def self.start(*args) = run(*args, Callback.new)
      end
      Consumer.start(nil, nil) rescue nil
    RUBY
    expect(statuses(report)).to include('Callback#to_proc' => :unreachable)
  end

  it 'keeps a trailing literal if any call forwards the right number of arguments' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def self.run(other, value) = [1].map(&value)
        def self.start(*args) = run(*args, Callback.new)
      end
      Consumer.start(nil, nil) rescue nil
      Consumer.start(nil)
    RUBY
  end

  [
    ['*others, value', 'head, *args', 'head, *args', 'Callback.new'],
    ['*others, value', '*args, tail', 'tail, *args', 'Callback.new'],
    ['*others, value, last', 'head, *args', 'head, *args', 'Callback.new, Other.new'],
    ['value, *others', 'head, *args', '*args, head', 'Callback.new'],
    ['value, *others', '*args, tail', '*args, tail', 'Callback.new'],
    ['value = Callback.new, last', 'head, *args', 'head, *args', 'Other.new'],
    ['value, last', '*args', '*args, *args', 'Callback.new'],
    ['head, value, *others, last', '*args', '*args, *args', 'Other.new, Callback.new'],
    ['*others, value, last', '*args', '*args, *args', 'Callback.new']
  ].each do |parameters, relay, passthrough, arguments|
    it "uses the actual length of #{passthrough} when binding #{parameters} via #{relay}" do
      expect_only_callback(analyze(<<~RUBY))
        class Consumer
          def self.run(#{parameters}) = [1].map(&value)
          def self.start(#{relay}) = run(#{passthrough})
        end
        Consumer.start(#{arguments})
      RUBY
    end
  end

  it 'keeps argument positions local to each arity of the wrapper' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def self.run(*args, value) = [1].map(&value)
        def self.start(first, *args) = run(first, *args)
      end
      Consumer.start(Callback.new)
      Consumer.start(Other.new, Callback.new)
    RUBY
  end

  it 'binds a position created by two callers that prepend arguments' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def self.run(value) = [1].map(&value)
        def self.trim(a, b, c, d, e, *tail) = run(*tail)
        def self.add(*args) = trim(1, 2, *args)
        def self.start(*args) = add(3, 4, *args)
      end
      Consumer.start(Other.new, Callback.new)
    RUBY
  end

  [
    ['a, value', '*args', '*args, *args'],
    ['*others, value', 'head, *args', 'head, *args'],
    ['value, *others', 'head, *args', '*args, head']
  ].each do |parameters, wrapper, forwarded|
    it "propagates the actual width of #{forwarded} through an additional relay" do
      expect_only_callback(analyze(<<~RUBY))
        class Consumer
          def self.run(#{parameters}) = [1].map(&value)
          def self.relay(#{wrapper}) = run(#{forwarded})
          def self.start(*args) = relay(*args)
        end
        Consumer.start(Callback.new)
      RUBY
    end
  end

  it 'keeps a possible input when a local array supplies all arguments of a rest wrapper' do
    report = analyze(<<~RUBY)
      class Consumer
        def self.run(value, *) = [1].map(&value)
        def self.start(head, *args) = run(*args, head)
      end
      values = [Callback.new]
      Consumer.start(*values)
    RUBY
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Callback#to_proc')
  end

  it 'stops a recursive relay that keeps appending arguments' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def self.run(value, *others) = [1].map(&value)
        def self.start(*args)
          return start(*args, Other.new) if args.size < 4

          run(*args)
        end
      end
      Consumer.start(Callback.new)
    RUBY
  end

  it 'reaches a late required parameter when a recursive call grows its argument list' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def self.run(a, b, c, d, e, value) = [1].map(&value)
        def self.start(*args)
          return start(*args, Callback.new) if args.size < 6

          run(*args)
        end
      end
      Consumer.start
    RUBY
  end

  it 'does not lose inputs when a second call site has a larger required arity' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def self.simple(value) = [1].map(&value)
        def self.run(a, b, c, d, e, f, g, value) = [1].map(&value)
        def self.start(*args)
          simple(nil, *args) if args.empty?
          return start(*args, Callback.new) if args.size < 8

          run(*args)
        end
      end
      Consumer.start
    RUBY
  end

  it 'binds a rest wrapper invoked by an implicit collection conversion' do
    expect_only_callback(analyze(<<~RUBY))
      class Items
        def run(value, *) = [1].map(&value)

        def to_ary(*args)
          run(Callback.new, *args)
          []
        end
      end
      Array(Items.new)
    RUBY
  end

  [
    ['cb, value = cb', '[1].map(&value)', 'Callback.new'],
    ['cb, value = cb, copy = value', 'relay(copy)', 'Callback.new'],
    ['cb = Callback.new, value = cb', 'relay(value)', ''],
    ['cb, value = cb, last', 'relay(value)', 'Callback.new, Other.new'],
    ['cb, value: cb', 'relay(value)', 'Callback.new'],
    ['cb:, value: cb', 'relay(value)', 'cb: Callback.new'],
    ['cb: Callback.new, value: cb', 'relay(value)', ''],
    ['cb = Other.new, value = cb', 'relay(value)', 'Other.new, Callback.new'],
    ['cb: Other.new, value: cb', 'relay(value)', 'cb: Other.new, value: Callback.new'],
    ['cb = Callback.new, *args, last, value: cb', 'relay(value)', 'Other.new']
  ].each do |parameters, use, arguments|
    it "resolves earlier arguments in (#{parameters}) for run(#{arguments})" do
      expect_only_callback(analyze(<<~RUBY))
        class Consumer
          def relay(cb) = [1].map(&cb)
          def run(#{parameters}) = #{use}
        end
        Consumer.new.run(#{arguments})
      RUBY
    end
  end

  [
    ['cb, value = cb', 'Callback.new, nil'],
    ['cb:, value: cb', 'cb: Callback.new, value: nil'],
    ['cb, value = cb, last', 'Callback.new, nil, Other.new']
  ].each do |parameters, arguments|
    it "stops default lookup at an explicit nil for (#{parameters})" do
      report = analyze(<<~RUBY)
        class Consumer
          def run(#{parameters}) = [1].map(&value)
        end
        Consumer.new.run(#{arguments})
      RUBY
      expect(statuses(report)).to include('Callback#to_proc' => :unreachable, 'Other#to_proc' => :unreachable)
    end
  end

  [
    ['cb, **opts', 'work(value: cb, **opts)', 'Callback.new'],
    ['cb = Callback.new, **opts', 'work(value: cb, **opts)', ''],
    ['cb, **opts', 'work(value: cb, **opts)', 'Other.new, value: Callback.new'],
    ['cb, **opts', 'work(**opts, value: cb)', 'Callback.new, value: Other.new'],
    ['cb:, **opts', 'work(value: cb, **opts)', 'cb: Callback.new'],
    ['cb, **opts', 'relay(value: cb, **opts)', 'Callback.new']
  ].each do |parameters, forward, arguments|
    it "binds #{forward} inside run(#{parameters}) with #{arguments}" do
      expect_only_callback(analyze(<<~RUBY))
        class Consumer
          def work(value:) = [1].map(&value)
          def relay(**options) = work(**options)
          def run(#{parameters}) = #{forward}
        end
        Consumer.new.run(#{arguments})
      RUBY
    end
  end

  it 'allows an explicit nil from a keyword splat to override the preceding parameter' do
    report = analyze(<<~RUBY)
      class Consumer
        def work(value:) = [1].map(&value)
        def run(cb, **opts) = work(value: cb, **opts)
      end
      Consumer.new.run(Callback.new, value: nil)
    RUBY
    expect(statuses(report)).to include('Callback#to_proc' => :unreachable)
  end

  it 'rebinds the default before passing the keyword request through an argument reorder' do
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def work(cb, value: cb) = [1].map(&value)
        def run(unused, cb, **opts) = work(cb, **opts)
      end
      Consumer.new.run(Other.new, Callback.new)
    RUBY
  end

  it 'resolves a long chain of defaults without nesting their cache metadata' do
    params = Array.new(300) { |i| "arg#{i + 1} = arg#{i}" }
    expect_only_callback(analyze(<<~RUBY))
      class Consumer
        def run(arg0, #{params.join(', ')}) = [1].map(&arg300)
      end
      Consumer.new.run(Callback.new)
    RUBY
  end
end
