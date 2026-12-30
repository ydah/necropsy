# frozen_string_literal: true

RSpec.describe 'Invalidation of reflective flow facts' do
  def flow(source, **options)
    body = Prism.parse(source).value.statements
    Necropsy::FlowInterpreter.new(constant_resolver: ->(name) { name }, **options).analyze(body)
  end

  [
    ['name = :Worker; [1].each { name = :Runner }; name', 'a captured assignment'],
    ['name = :Worker; [1].each { [2].each { name = :Runner } }; name', 'a nested captured assignment'],
    ['name = :Worker; [1].each { name, other = :Runner, 0 }; name', 'a captured multi-assignment'],
    ['name = :Worker; name, other = :Runner, 0; name', 'a multi-assignment'],
    ["name = 'Worker'; (-> { name = 'Runner' }).call; name", 'a captured assignment in an immediately invoked lambda'],
    ["name = 'Worker'; (-> { name.replace('Runner') }).call; name", 'a mutation in an immediately invoked lambda'],
    ["name = 'Worker'; copy = name; (-> { copy.replace('Runner') }).call; name", 'a captured alias mutation in an immediately invoked lambda'],
    ["name = 'Worker'; [1].each { (-> { name = 'Runner' }).call }; name", 'a captured assignment in a lambda invoked inside a block'],
    ["name = 'Worker'; op = :replace; [1].each { name.send(op, 'Runner') }; name", 'a captured mutation selector in a block'],
    ["name = 'Worker'; [1].each { name.send(operation, 'Runner') }; name", 'an unresolved mutation selector in a block'],
    ["name = 'Worker'; name.replace('Runner'); name", 'a string replacement'],
    ["name = 'Worker'; copy = name; copy.replace('Runner'); name", 'an alias replacement'],
    ["name = 'Worker'; [1].each { copy = name; copy.replace('Runner') }; name", 'an alias in a block'],
    ["name = 'Worker'; copy = name; copy.send(:replace, 'Runner'); name", 'a literal mutating send'],
    ['names = [:Worker]; copy = names; copy[0] = :Runner; names[0]', 'an array mutation'],
    ['names = {job: :Worker}; copy = names; copy.store(:job, :Runner); names[:job]', 'a hash mutation'],
    ["name = 'Worker'; copy = flag ? name : 'Other'; copy.replace('Runner'); name", 'a mutation through a branch alias'],
    ["name = 'Worker'; copy = flag ? name : 'Other'; name.replace('Runner'); copy", 'a mutation feeding a branch alias'],
    ["names = ['Worker']; name = names[0]; name.replace('Runner'); names[0]", 'a mutation through an array element alias'],
    ["name = 'Worker'; names = {job: name}.freeze; name.replace('Runner'); names[:job]", 'a mutation inside a frozen hash'],
    ["name = 'Worker'; names = [name]; names.each { |copy| copy.replace('Runner') }; name", 'a mutation through a yielded alias']
  ].each do |source, description|
    it "widens a fact affected by #{description}" do
      expect(flow(source).return_fact).to have_attributes(kind: :unknown, exact: false)
    end
  end

  it 'keeps symbol facts through blocks without captured writes' do
    result = flow('name = :Worker; [1].each { |name| name = :Runner }; [1].each { name.to_s }; name')
    expect(result.return_fact).to have_attributes(kind: :symbol_set, values: ['Worker'], exact: true)
  end

  it 'keeps literal string facts through nonmutating calls' do
    result = flow("name = 'Worker'; copy = name; !copy; copy.upcase; copy.send(:size); name")
    expect(result.return_fact).to have_attributes(kind: :string_set, values: ['Worker'], exact: true)
  end

  it 'keeps unrelated string facts through a mutation' do
    result = flow("name = 'Worker'; other = 'Other'; other.replace('Runner'); name")
    expect(result.return_fact).to have_attributes(kind: :string_set, values: ['Worker'], exact: true)
  end

  it 'keeps facts through lambda creation and mutation of a shadowing lambda parameter' do
    result = flow(<<~RUBY)
      name = 'Worker'
      [1].each { -> { name.replace('Runner') } }
      [1].each { (->(name) { name.replace('Runner') }).call('Other') }
      name
    RUBY

    expect(result.return_fact).to have_attributes(kind: :string_set, values: ['Worker'], exact: true)
  end

  it 'does not use a captured value for a shadowing lambda parameter' do
    result = flow("name = 'Worker'; (->(name) { name }).call('Other')")

    expect(result.return_fact.values).not_to include('Worker')
  end

  it 'reads a capture after arguments to an immediately invoked lambda have run' do
    result = flow("name = 'Worker'; (->(*) { name }).call(name = 'Runner')")

    expect(result.return_fact).to have_attributes(kind: :string_set, values: ['Runner'], exact: true)
  end

  it 'does not return an obsolete captured value when the lambda mutates it through an argument' do
    result = flow("name = 'Worker'; (->(copy) { copy.replace('Runner'); name }).call(name)")

    expect(result.return_fact).to have_attributes(kind: :unknown, exact: false)
  end

  it 'keeps a target reachable when a block invokes a lambda that changes the dispatch name' do
    source = <<~RUBY
      class Job
        def self.before = :before
        def self.after = :after
      end

      class Entry
        def self.run
          name = 'before'
          [1].each { (-> { name = 'after' }).call }
          Job.public_send(name)
        end
      end
    RUBY

    scope = Module.new
    scope.module_eval(source)
    expect(scope::Entry.run).to eq(:after)

    config = { entry_points: { extra: ['Entry.run'] }, cache: { enabled: false } }
    with_project(files: { 'lib/job.rb' => source }, config: config) do |root|
      report = Necropsy.analyze(root: root)

      expect(report.graph.call_sites.none? { |site| site.metadata['finite_dynamic_dispatch'] }).to be(true)
      expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id }).not_to include('Job.after')
    end
  end

  it 'does not prove dispatch to an obsolete name after a captured write' do
    source = <<~RUBY
      module Namespace
        class Worker
          def run = :worker
        end
        class Runner
          def run = :runner
        end
      end
      class Caller
        def self.run
          name = :Worker
          [1].each { name = :Runner }
          Namespace.const_get(name).new.run
        end
      end
    RUBY
    scope = Module.new
    scope.module_eval(source)
    expect(scope::Caller.run).to eq(:runner)

    config = { entry_points: { extra: ['Caller.run'] }, cache: { enabled: false } }
    with_project(files: { 'lib/job.rb' => source }, config: config) do |root|
      report = Necropsy.analyze(root: root)
      site = report.graph.call_sites.find { |call| call.message == 'run' }
      lookup = report.graph.method_lookup(site)
      expect(lookup).not_to be_complete
      expect(lookup.targets.map(&:symbol_id)).to include('Namespace::Runner#run')
      expect(report.findings.map { |finding| [finding.node.symbol_id, finding.classification] })
        .not_to include(['Namespace::Runner#run', :unreachable])
    end
  end

  [
    '[Callback.new].each { |callback| [1].map(&callback) }',
    '[Callback.new].map { [1].map(&_1) }',
    '[Callback.new].each { [1].map(&it) }',
    '[Callback.new].each { |object| copy = object; [1].map(&copy) }',
    '[Other.new].each { |object| object = Callback.new; [1].map(&object) }',
    '[[Callback.new]].each { |items| [1].map(&items[0]) }'
  ].each do |code|
    it "tracks one block parameter in #{code}" do
      if code.include?('&it)') && Prism.parse(code).value.statements.body.first.block.parameters&.type != :it_parameters_node
        skip 'Prism does not parse implicit it parameters'
      end
      source = <<~RUBY
        class Callback
          def to_proc = ->(v) { v }
        end
        class Other
          def to_proc = ->(v) { v }
        end
        #{code}
      RUBY
      with_project(files: { 'bin/run.rb' => source }) do |root|
        report = Necropsy.analyze(root: root)
        expect(report.findings.map { |finding| finding.node.symbol_id }).to eq(['Other#to_proc'])
      end
    end
  end

  [
    'class Array; def hello = 1; end',
    'class Array; def map = 1; end',
    'class Array; def self.each = 1; end',
    'class << Array; def each = 1; end',
    'class Array; class << self; define_method(:each) { 1 }; end; end',
    'class Array; method(:define_method).call(:map) { 1 }; end',
    'module Hook; end; String.extend(Hook)',
    'module Nested; class Array; def each = 1; end; end',
    'Array.send(:new)',
    'Array.send(:define_method, :map) { 1 }',
    'Array.alias_method(:copy_each, :each)',
    'module Empty; end; Array.extend(Empty)',
    'class Array; extend Module.new; end',
    'operation = :to_s; Array.method(operation).call',
    'Array.method(:class_eval).call { def unrelated = 1 }',
    ['class Array; def each = 1; end', :map]
  ].each do |change, selector|
    selector ||= :each
    it "still tracks Array##{selector} yields after #{change}" do
      source = <<~RUBY
        class Callback
          def to_proc = ->(value) { value }
        end
        [Callback.new].#{selector} { |callback| [1].map(&callback) }
      RUBY
      with_project(files: { 'lib/a_change.rb' => change, 'lib/z_use.rb' => source }) do |root|
        report = Necropsy.analyze(root: root)
        expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Callback#to_proc')
      end
    end
  end

  [
    ['lib/z_override.rb', 'class Array; def each = yield(Callback.new); end'],
    ['lib/z_override.rb', 'class Array; a = self; def a.install; define_method(:each) { |&b| b.call(Callback.new) }; end; end; Array.install'],
    ['lib/z_override.rb', 'class Array; def (self).install; define_method(:each) { |&b| b.call(Callback.new) }; end; end; Array.install'],
    ['lib/z_override.rb', 'module Hooks; def each = yield(Callback.new); end; Array.prepend(Hooks)'],
    ['lib/z_override.rb', 'Array.class_eval { def each = yield(Callback.new) }'],
    ['lib/z_override.rb', 'List = Array; List.define_method(:each) { |&block| block.call(Callback.new) }'],
    ['lib/z_override.rb', 'module Hooks; List = Array; List.define_method(:each) { |&block| block.call(Callback.new) }; end'],
    ['lib/z_override.rb', 'Array.send(:define_method, :each) { |&block| block.call(Callback.new) }'],
    ['lib/z_override.rb', 'operation = :define_method; Array.send(operation, :each) { |&block| block.call(Callback.new) }'],
    ['lib/z_override.rb', 'name = :each; Array.define_method(name) { |&block| block.call(Callback.new) }'],
    ['lib/z_override.rb', 'class Array; def iterate = yield(Callback.new); alias each iterate; end'],
    ['lib/z_override.rb', 'class Array; def iterate = yield(Callback.new); alias_method :each, :iterate; end'],
    ['lib/z_override.rb', 'def install; Array.define_method(:each) { |&block| block.call(Callback.new) }; end; install'],
    ['lib/z_override.rb', 'class Array; def self.install; def each = yield(Callback.new); end; end; Array.install'],
    ['lib/z_override.rb', <<~RUBY],
      class Array
        class << self
          def install
            define_method(:each) { |&block| block.call(Callback.new) }
          end
        end
      end
      Array.install
    RUBY
    ['lib/z_override.rb', 'class << Array; def install; self.define_method(:each) { |&b| b.call(Callback.new) }; end; end; Array.install'],
    ['lib/z_override.rb', 'class Array; method(:define_method).call(:each) { |&b| b.call(Callback.new) }; end'],
    ['lib/z_override.rb', <<~RUBY],
      module Hook
        def self.extended(receiver)
          receiver.define_method(:each) { |&block| block.call(Callback.new) }
        end
      end
      class Array
        extend Hook
      end
    RUBY
    ['lib/a_override.rb', 'List = Array; List.define_method(:each) { |&block| block.call(Callback.new) }; List = Class.new'],
    ['lib/z_override.rb', 'class Array; def map = yield(Callback.new); end', :map],
    ['lib/z_override.rb', 'class Array; def each = yield(Callback.new); end', :filter_map],
    ['lib/z_override.rb', 'module Enumerable; def flat_map = yield(Callback.new); end', :flat_map],
    ['spec/override_spec.rb', 'class Array; def each = yield(Callback.new); end']
  ].each do |file, override, selector|
    it "does not assume literal yields after #{override} in #{file}" do
      code = <<~RUBY
        class Callback
          def fire = 1
        end
        class Other
          def fire = 2
        end
        [Other.new].#{selector || :each} { |item| item.fire }
      RUBY
      with_project(files: { 'bin/run.rb' => code, file => override }) do |root|
        report = Necropsy.analyze(root: root)
        expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Callback#fire')
      end
    end
  end

  it 'widens a branch that can produce either an array or a hash' do
    result = flow('value = condition ? [Item.new] : {}; value')

    expect(result.return_fact).to have_attributes(kind: :unknown, exact: false)
    expect(Necropsy::ValueFact.new(kind: :container)).not_to be_readable_container
  end
end
