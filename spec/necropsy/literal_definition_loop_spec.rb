# frozen_string_literal: true

RSpec.describe 'methods defined by a literal array loop' do
  def analyze(source)
    config = { entry_points: { extra: ['Entry.run'] }, cache: { enabled: false } }
    with_project(files: { 'lib/proxy.rb' => source }, config: config) { |root| Necropsy.analyze(root: root) }
  end

  it 'pairs each private definition with its own captured selector and keeps other methods reviewable' do
    source = <<~RUBY
      class Handler
        def start = prepare
        def finish = clean
        private def prepare = :ready
        private def clean = :unused
      end
      class Proxy
        def run = start
        private
        %i[start finish].each do |name|
          define_method(name) do |*args, **kwargs, &block|
            Handler.new.public_send(name, *args, **kwargs, &block)
          end
        end
        def spare = :unused
      end
      class Entry
        def self.run = Proxy.new.run
      end
    RUBY
    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Entry.run).to eq(:ready)
    report = analyze(source)
    graph = report.graph
    expect(graph.call_sites.map(&:message).count('each')).to eq(1)
    %w[start finish].each do |name|
      definition = graph.nodes.fetch("Proxy##{name}")
      expect(definition).to have_attributes(visibility: :private, defined_via: :define_method)
      sites = graph.call_sites.select { |call| call.caller_id == definition.graph_id }
      expect(sites.map(&:message)).to contain_exactly(name, 'new', 'initialize')
      expect(sites).to include(have_attributes(message: name, metadata: include('original_message' => 'public_send')))
    end
    expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id })
      .to contain_exactly('Handler#finish', 'Handler#clean', 'Proxy#finish', 'Proxy#spare')
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'preserves singleton names and ordinary calls in the generated body' do
    report = analyze(<<~RUBY)
      class Handler
        def self.start = :ready
        def self.finish = :unused
      end
      class Proxy
        %w[start finish].each do |name|
          define_singleton_method(name) do
            trace
            Handler.send(name)
          end
        end
        def self.trace = :recorded
      end
      class Entry
        def self.run = Proxy.start
      end
    RUBY

    expect(report.graph.nodes.fetch('Proxy.start').defined_via).to eq(:define_singleton_method)
    expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id })
      .to contain_exactly('Handler.finish', 'Proxy.finish')
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  %w[define_method define_singleton_method].each do |macro|
    it "keeps calls to an overridden #{macro} in the literal loop" do
      source = <<~RUBY
        class Job
          def self.run = :alive
          def self.unused = :idle
        end
        class Proxy
          def self.#{macro}(name, &block)
            block.call
          end
          %i[run unused].each { |name| #{macro}(name) { Job.public_send(name) } }
        end
        class Entry
          def self.run = Proxy.new
        end
      RUBY
      report = analyze(source)

      expect(report.graph.method_nodes.map(&:symbol_id)).to contain_exactly(
        'Job.run', 'Job.unused', "Proxy.#{macro}", 'Entry.run'
      )
      sites = report.graph.call_sites
      expect(sites.count { |call| call.message == macro }).to eq(1)
      expect(sites.filter_map { |call| call.message if call.metadata['original_message'] == 'public_send' })
        .to contain_exactly('run', 'unused')
      expect(report.findings.select(&:actionable?)).to be_empty
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
    end
  end

  it 'keeps real definitions when an override is declared in a conditional branch' do
    report = analyze(<<~RUBY)
      class Proxy
        if false
          def self.define_method(name, &block) = block.call
        end
        %i[run unused].each { |name| define_method(name) { :ready } }
      end
      class Entry
        def self.run = Proxy.new.run
      end
    RUBY

    expect(report.graph.nodes.fetch('Proxy#run').defined_via).to eq(:define_method)
    expect(report.graph.nodes.fetch('Proxy#unused').defined_via).to eq(:define_method)
  end

  it 'attributes positional and keyword defaults to the method that evaluates them' do
    source = <<~RUBY
      class Proxy
        %i[start finish].each do |name|
          define_method(name) { |value = prepare| value }
        end
        private def prepare = :ready
        private def spare = :unused
      end
      class Entry
        def self.proxy = Proxy.new
        define_singleton_method(:run) { |target: proxy| target.start }
      end
    RUBY
    scope = Module.new
    scope.module_eval(source)
    expect(scope::Entry.run).to eq(:ready)
    report = analyze(source)

    expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id })
      .to contain_exactly('Proxy#finish', 'Proxy#spare')
  end

  it 'keeps dynamic blockers for unsupported names, parameter bindings and body effects' do
    source = <<~RUBY
      class Proxy
        [:a, 'b'].each { |name| define_method(name) { send(name) } }
        [:c, other].each { |name| define_method(name) { send(name) } }
        %i[d e f g h i j k l].each { |name| define_method(name) { send(name) } }
        %i[m].each { |name, other| define_method(name) { send(name) } }
        %i[n].each { |name| define_method(name) { |name| send(name) } }
        %i[o].each { |name| define_method(name) { name = :p; send(name) } }
        %w[q].each { |name| define_method(name) { name.replace('r'); send(name) } }
        %i[s].each { |name| name = :t; define_method(name) { send(name) } }
        %i[u].each { |name| define_method(name) { %i[v].each { |n| define_method(n) { send(n) } } } }
        %i[w].each { |name| define_method(something_else) { send(name) } }
        %i[x].each { |name| define_method(name, &handler) }
        %i[y].each { define_method(_1) { :missing } }
      end
    RUBY
    graph = analyze(source).graph
    expect(graph.method_nodes).to be_empty
    expect(graph.blockers.count { |blocker| blocker.kind == :dynamic_definition }).to eq(13)
    expect(graph.call_sites.map(&:message)).to include('other', 'something_else', 'handler')
  end
end
