# frozen_string_literal: true

RSpec.describe 'parameter values forwarded into implicit conversions' do
  def analyze(body, call = 'Consumer.new.start(Callback.new)', prelude: '')
    source = <<~RUBY
      class Callback
        private def to_proc = ->(value) { value }
      end
      class Other
        private def to_proc = ->(value) { value }
      end
      #{prelude}
      class Consumer
        def take(cb) = [1].map(&cb)
        def named(cb:) = take(cb)
        #{body}
      end
      #{call}
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      report = Necropsy.analyze(root: root)
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
    end
  end

  [
    'take((cb))', '[1].map(&(cb))',
    'copy = cb; [Other.new].each { |item| take(copy) }',
    'copy = cb; [Other.new].each { |cb| named(cb: copy) }',
    '[Other.new].each { |item| copy = cb; take(copy) }',
    '[Other.new].each { |item| item = cb; [1].map(&item) }',
    '[Other.new].each { |item| item = cb; take(item) }',
    '[cb].each { |item| take(item) }',
    '[cb].map { |item| [1].map(&item) }',
    '[cb].each { |cb| take(cb) }',
    '[cb].each { take(_1) }',
    '[Other.new].each { |item| [cb].each { |inner| take(inner) } }',
    'fn = ->(item) { take(item) }; fn.call(cb)',
    'fn = ->(item) { [1].map(&item) }; copy = fn; copy[cb]',
    'fn = ->(item:) { take(item) }; fn.call(item: cb)',
    'fn = -> { take(_1) }; fn.yield(cb)',
    'fn = ->(item) { item }; take(fn.call(cb))',
    '->(item) { take(item) }.call(cb)',
    '(->(cb) { [1].map(&cb) })[cb]',
    '->(item) { named(cb: item) }.yield(cb)',
    '-> { take(_1) } === cb',
    '-> { take(_2) }.call(Other.new, cb)',
    '->(first, second) { take(second) }.call(Other.new, cb)',
    '->(item = Other.new) { take(item) }.call(cb)',
    '->(item = cb) { take(item) }.call',
    '->(*head, item) { take(item) }.call(Other.new, cb)',
    '->(first = Other.new, item) { take(item) }.call(cb)',
    '->(item: cb) { take(item) }.call',
    '->(item:) { take(item) }.call(item: cb)',
    '->(cb:) { take(cb) }.call(cb:)',
    '->(item:) { take(item) }.call(**{item: cb})',
    'named(cb:)',
    'take(*nil, cb)',
    'empty = nil; take(*empty, cb)',
    '1.times { ->(item) { take(item) }.call(cb) }',
    '->(first, item:) { take(item) }.call(Other.new, item: cb)',
    '->(item) { take(item) }.call(*[cb])',
    'take(->(item) { item }.call(cb))',
    '->(item) { ->(copy) { take(copy) }.call(item) }.call(cb)',
    'take([cb, Other.new].first)',
    'take([Other.new, cb].last)',
    'send(*[:take, cb])', 'public_send(*[:take, cb])', '__send__(*[:take], cb)'
  ].each do |operation|
    it "resolves #{operation}" do
      findings = analyze("def start(cb); #{operation}; end")
      expect(findings['Callback#to_proc']).not_to eq(:unreachable)
      expect(findings).to include('Other#to_proc' => :unreachable)
    end
  end

  [
    'take(->(v) { ARGV.empty? ? v : nil }.call(cb))',
    'take(ARGV.empty? ? cb : nil)',
    '[1].map(&(ARGV.empty? ? cb : nil))',
    'value = ARGV.empty? ? cb : nil; take(value)',
    'value = nil; value = cb if ARGV.empty?; take(value)',
    'named(cb: ARGV.empty? ? cb : nil)'
  ].each do |operation|
    it "keeps the conditional input for #{operation} without claiming it always runs" do
      findings = analyze("def start(cb); #{operation}; end")
      expect(findings).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
    end
  end

  [
    'take(ARGV.empty? ? left : right)',
    'named(cb: ARGV.empty? ? left : right)',
    'take(ARGV.empty? ? left : Other.new)',
    '[left, Other.new].each { |item| take(item) }'
  ].each do |operation|
    it "keeps both possible callbacks through #{operation}" do
      findings = analyze("def start(left, right); #{operation}; end", 'Consumer.new.start(Callback.new, Other.new)')
      %w[Callback Other].each { |owner| expect(findings["#{owner}#to_proc"]).not_to eq(:unreachable) }
    end
  end

  [
    '[Other.new].each { |cb| take(cb) }',
    '[Other.new].each { |cb| copy = cb; take(copy) }',
    '[Other.new].each { |cb| named(cb: cb) }',
    '[Other.new].each { |item; cb| cb = Other.new; take(cb) }',
    '[Other.new].each { |item| [Other.new].each { |cb| take(cb) } }'
  ].each do |operation|
    it "does not read a shadowed method argument in #{operation}" do
      findings = analyze("def start(cb); #{operation}; end")
      expect(findings).to include('Callback#to_proc' => :unreachable)
      expect(findings).not_to have_key('Other#to_proc')
    end
  end

  [
    'unknown.each { |cb| copy = (cb); take(copy) }',
    'unknown.each { |cb| [1].map(&(cb)) }',
    'unknown.each { |cb| [Other.new].each { |_item| take(cb) } }',
    'unknown.each { |cb| [Other.new].each { |_item| copy = cb; take(copy) } }',
    'unknown.each { |item; cb| take((cb)) }',
    '->(cb) { take((cb)) }.call(Other.new)',
    '->(first, second) { take(first) }.call(Other.new, cb)',
    '->(cb:) { take(cb) }.call(cb: Other.new)',
    '->(item = cb) { take(item) }.call(Other.new)',
    '->(item: cb) { take(item) }.call(item: Other.new)',
    '->(first = Other.new, item) { take(first) }.call(Other.new, cb)',
    '->(item) { item = Other.new; take(item) }.call(cb)',
    'fn = ->(cb) { take(cb) }; fn.call(Other.new)',
    'fn = ->(obj) { obj }; fn.call(cb); take(fn.call(Other.new))',
    'fn = ->(item) { take(item) }; fn = ->(item) { take(Other.new) }; fn.call(cb)',
    '->(item) { take(item) }; cb'
  ].each do |operation|
    it "keeps unrelated outer arguments out of #{operation}" do
      findings = analyze("def start(cb); #{operation}; end")
      expect(findings).to include('Callback#to_proc' => :unreachable)
    end
  end

  %w[first last].each do |reader|
    it "retains both possible elements if Array##{reader} has been replaced" do
      override = "class Array; def #{reader} = self[1]; end"
      findings = analyze("def start(cb); take([Other.new, cb].#{reader}); end", prelude: override)

      expect(findings).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :blocked)
    end

    it "does not convert one element when Array##{reader} returns a slice" do
      findings = analyze("def start(cb); take([cb].#{reader}(1)); end")
      expect(findings).to include('Callback#to_proc' => :unreachable)
    end
  end

  it 'keeps a method argument reachable through an alias of the array' do
    findings = analyze('def start(cb); values = [Other.new, cb]; take(values.last); end')
    expect(findings).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
  end

  it 'distinguishes a keyword overwritten by incoming options' do
    findings = analyze('def start(cb, **options); named(cb: ARGV.empty? ? cb : nil, **options); end')
    expect(findings).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
  end

  [%w[define_method Consumer.new], %w[define_singleton_method Consumer]].each do |macro, receiver|
    ['|cb| Consumer.new.take((cb))', '|cb| copy = cb; Consumer.new.take(copy)', '|*args| Consumer.new.take(args.first)',
     '|cb| [Other.new].each { |cb| Consumer.new.take(cb) }; [1].map(&cb)'].each do |body|
      it "binds arguments in #{macro} { #{body} }" do
        findings = analyze("#{macro}(:start) { #{body} }", "#{receiver}.start(Callback.new)")
        expect(findings).not_to have_key('Callback#to_proc')
      end
    end

    it "uses the factory result of #{macro}" do
      findings = analyze("#{macro}(:start) { Callback.new }", "Consumer.new.take(#{receiver}.start)")
      expect(findings).not_to have_key('Callback#to_proc')
      expect(findings).to include('Other#to_proc' => :unreachable)
    end
  end

  [
    'take(cb.itself)', 'cb = cb.itself; take(cb)', 'take(cb.dup)', 'take(cb.clone)',
    'cb ||= Other.new; take(cb)', 'cb &&= cb; named(cb: cb)',
    'cb = Other.new unless ARGV.empty?; take(cb)',
    '[ARGV.empty? ? cb : Other.new].each { |item| take(item) }',
    'take([Other.new, cb][-1])', 'named(cb: [cb, Other.new].fetch(-2))',
    'a = ARGV.empty? ? [Other.new, cb] : [cb]; take(a[-1])'
  ].each do |operation|
    it "retains the parameter after #{operation}" do
      findings = analyze("def start(cb); #{operation}; end")
      expect([nil, :blocked]).to include(findings['Callback#to_proc'])
    end
  end

  it 'keeps a replacement returned by a custom identity method' do
    prelude = 'class Callback; def itself = Other.new; end'
    findings = analyze('def start(cb); take(cb.itself); end', prelude: prelude)
    expect([nil, :blocked]).to include(findings['Other#to_proc'])
  end

  it 'does not turn a conditional block-local assignment into a method argument' do
    findings = analyze('def start(cb); [Other.new].each { |cb| cb ||= Other.new; take((cb)) }; end')
    expect(findings).to include('Callback#to_proc' => :unreachable)
  end

  it 'keeps both keyword alternatives when later options omit the key' do
    findings = analyze('def start(other, **opts); named(cb: ARGV.empty? ? Callback.new : other, **opts); end',
                       'Consumer.new.start(Other.new)')
    expect(findings).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :blocked)
  end

  it 'uses the supplied keyword when later options replace both alternatives' do
    findings = analyze('def start(other, **opts); named(cb: ARGV.empty? ? Callback.new : other, **opts); end',
                       'Consumer.new.start(Other.new, cb: Other.new)')
    expect(findings).to include('Callback#to_proc' => :unreachable)
    expect([nil, :blocked]).to include(findings['Other#to_proc'])
  end

  %w[send __send__ public_send].each do |dispatch|
    [
      'DISPATCH(*[:public_send, :wrapped, cb])',
      'DISPATCH(*[:method, :wrapped]).call(cb)',
      "name = 'take'; DISPATCH(*[name, (name.replace('wrapped'); cb)])"
    ].each do |operation|
      it "retains the eventual target of #{dispatch} via #{operation}" do
        body = operation.sub('DISPATCH', dispatch)
        findings = analyze("def wrapped(cb) = take(cb); def start(cb); #{body}; end")
        expect([nil, :blocked]).to include(findings['Consumer#wrapped'])
      end
    end

    ['def DISPATCH(_name, value) = wrapped(value)', 'define_method(:DISPATCH) { |_name, value| wrapped(value) }',
     'def dispatch_to(_name, value) = wrapped(value); alias DISPATCH dispatch_to',
     'if ARGV.empty?; def DISPATCH(_name, value) = wrapped(value); end',
     'def self.install; define_method(:DISPATCH) { |_name, value| wrapped(value) }; end; install'].each do |definition|
      it "retains the implementation and its argument for #{definition.sub('DISPATCH', dispatch)}" do
        body = <<~RUBY
          def wrapped(cb) = take(cb)
          #{definition.sub('DISPATCH', dispatch)}
          def start(cb) = #{dispatch}(*[:absent, cb])
        RUBY
        findings = analyze(body)
        ["Consumer##{dispatch}", 'Consumer#wrapped', 'Callback#to_proc'].each do |id|
          expect([nil, :blocked]).to include(findings[id])
        end
      end
    end
  end

  %w[first last [](-1) fetch(-1) dig(-1)].each do |reader|
    it "keeps dispatch open when another method changes an array before #{reader}" do
      body = <<~RUBY
        def replace(values) = values.replace([Callback.new])
        def start(cb)
          values = [Other.new]
          replace(values)
          values.#{reader}.fire
        end
      RUBY
      findings = analyze(body, prelude: 'class Callback; def fire = 1; end; class Other; def fire = 2; end')
      expect([nil, :blocked]).to include(findings['Callback#fire'])
    end
  end

  it 'keeps dispatch open after a per-object array reader override' do
    body = 'def start(cb); items = [Other.new]; def items.first = Callback.new; items.first.fire; end'
    findings = analyze(body, prelude: 'class Callback; def fire = 1; end; class Other; def fire = 2; end')
    expect([nil, :blocked]).to include(findings['Callback#fire'])
  end

  [
    'take([build].first)',
    'take([Other.new, build].last)',
    'take([build].fetch(-1))',
    'take(ARGV.empty? ? build : nil)',
    'take(ARGV.empty? ? build : other)',
    'named(cb: ARGV.empty? ? build : other, **opts)',
    'cb = ARGV.empty? ? build : nil; take(cb)',
    'take(build_maybe)'
  ].each do |operation|
    it "retains a possible factory result in #{operation}" do
      body = <<~RUBY
        def build = Callback.new
        def build_maybe = ARGV.empty? ? Callback.new : nil
        def start(other, **opts); #{operation}; end
      RUBY
      findings = analyze(body, 'Consumer.new.start(Other.new)')
      expect(findings).to include('Callback#to_proc' => :blocked)
    end
  end

  it 'keeps both possible factory results alongside inline arguments' do
    body = <<~RUBY
      def build = Callback.new
      def alternate = Other.new
      def start(cb) = take(ARGV.empty? ? build : alternate)
    RUBY
    expect(analyze(body)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :blocked)
  end

  it 'keeps a concrete input alongside a factory result' do
    body = 'def build = Callback.new; def start(cb) = take(ARGV.empty? ? build : Other.new)'
    expect(analyze(body)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :blocked)
  end

  it 'keeps all arguments observed at different invocations of a stored lambda' do
    body = 'def start(cb); fn = ->(v) { take(v) }; fn.call(cb); fn.call(Other.new); end'
    expect(analyze(body)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :blocked)
  end

  it 'handles a stored lambda that receives its own result as a splat' do
    body = 'def start(cb); fn = ->(x) { x }; value = fn.call(nil); fn.call(value); take(*value, cb); end'
    expect(analyze(body)['Callback#to_proc']).not_to eq(:unreachable)
  end

  [
    'args = ARGV.empty? ? [cb] : [Other.new]; take(*args)',
    'args = ARGV.empty? ? [] : [nil]; take(*args, cb)',
    'opts = ARGV.empty? ? {cb: cb} : {cb: Other.new}; named(**opts)',
    'items = ARGV.empty? ? [cb] : [Other.new]; take(items.first)',
    'items = ARGV.empty? ? [Other.new, cb] : [Other.new]; take(items.last)'
  ].each do |operation|
    it "keeps a joined container visible without a rest parameter in #{operation}" do
      findings = analyze("def start(cb); #{operation}; end")
      expect([nil, :blocked]).to include(findings['Callback#to_proc'])
    end
  end

  [
    ['*head, value, tail, **opts', 'cb, Other.new, k: 1'],
    ['*head, value, tail, **', 'cb, Other.new, **{k: 1}'],
    ['value = cb, tail, **opts', 'Other.new, k: 1'],
    ['*head, value, tail', 'cb, Other.new, **{}'],
    ['*head, value, tail', 'cb, Other.new, **nil'],
    ['value = cb, tail', 'Other.new, **{}'],
    ['value: cb', '**nil'],
    ['item = cb, value = item', ''],
    ['value = Other.new, tail = cb', 'cb, Other.new'],
    ['value', '*[*[cb]]'],
    ['ignored = Other.new, value', '*nil, cb'],
    ['(value, ignored)', '[cb, Other.new]']
  ].each do |parameters, args|
    ['fn = LAMBDA; fn.call', 'LAMBDA.call'].each do |invoke|
      it "binds #{parameters} in #{invoke} with #{args}" do
        op = invoke.sub('LAMBDA', "->(#{parameters}) { take(value) }")
        findings = analyze("def start(cb); #{op}(#{args}); end")
        expect([nil, :blocked]).to include(findings['Callback#to_proc'])
        expect(findings).to include('Other#to_proc' => :unreachable)
      end
    end
  end

  [
    'fn = ->(x) { x }; def fn.call(x) = Callback.new; fn.call(Other.new).fire',
    'fn = ->(x) { x }; fn.define_singleton_method(:call) { |x| Callback.new }; fn.call(Other.new).fire',
    '->(*xs, value, tail, **keys) { value.fire }.call(Callback.new, Other.new, k: true)',
    '->(*xs, value, tail) { value.fire }.call(Callback.new, Other.new, **empty)'
  ].each do |operation|
    it "does not narrow the receiver incorrectly in #{operation}" do
      body = "def empty = {}; def start(cb); #{operation}; end"
      findings = analyze(body, prelude: 'class Callback; def fire = 1; end; class Other; def fire = 2; end')
      expect([nil, :blocked]).to include(findings['Callback#fire'])
    end
  end
end
