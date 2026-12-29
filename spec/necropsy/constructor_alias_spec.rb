# frozen_string_literal: true

RSpec.describe 'Constructors through class objects' do
  it 'keeps ordinary singleton calls on the same finite class receivers as new' do
    source = <<~RUBY
      class First
        def self.run; end
        def self.only; end
      end
      class Second
        def self.run; end
        def self.only; end
      end
      class Other
        def self.run; end
      end
      TARGET = First
      class Caller
        def self.start(flag)
          klass = flag ? First : Second
          klass.run
          TARGET.only
        end
      end
    RUBY

    with_project(files: { 'lib/job.rb' => source }, config: { entry_points: { extra: ['Caller.start'] } }) do |root|
      result = Necropsy.analyze(root: root)
      expect(result.findings.to_h { |f| [f.node.symbol_id, f.classification] }).to eq(
        'Other.run' => :unreachable, 'Second.only' => :unreachable
      )
    end
  end

  it 'follows constant and local aliases from an executable without retaining unrelated methods' do
    definitions = <<~RUBY
      class Job
        private def initialize = setup
        def perform = :job
        private def setup = :ready
      end
      JOB = Job
      class Future
        protected def initialize = prepare
        def perform = :future
        private def prepare = :ready
      end
      class Other
        def perform = :unused
      end
    RUBY
    executable = <<~RUBY
      #!/usr/bin/env ruby
      require_relative '../lib/jobs'
      JOB.new.perform
      klass = Future
      klass.new.perform
    RUBY

    with_project(files: { 'lib/jobs.rb' => definitions, 'bin/work' => executable }) do |root|
      result = Necropsy.analyze(root: root)
      sites = result.graph.call_sites.select { |site| site.file == 'bin/work' }
      targets = sites.select { |site| %w[initialize perform].include?(site.message) }.map do |site|
        lookup = result.graph.method_lookup(site)
        expect(lookup).to be_complete
        lookup.targets.map(&:symbol_id)
      end

      expect(targets).to contain_exactly(['Job#initialize'], ['Job#perform'], ['Future#initialize'], ['Future#perform'])
      expect(result.findings).to contain_exactly(
        have_attributes(node: have_attributes(symbol_id: 'Other#perform'), classification: :unreachable)
      )
    end
  end

  it 'leaves unrelated instance methods unreachable after exact hash and array lookups' do
    source = <<~RUBY
      #!/usr/bin/env ruby
      class Fast
        def perform = :fast
      end
      class Slow
        def perform = :slow
      end
      registry = { fast: Fast.new, slow: Slow.new }
      registry.fetch(:fast).perform
      handlers = [Slow.new, Fast.new]
      handlers[1].perform
    RUBY

    with_project(files: { 'bin/work' => source }) do |root|
      result = Necropsy.analyze(root: root)

      expect(result.findings).to contain_exactly(
        have_attributes(node: have_attributes(symbol_id: 'Slow#perform'), classification: :unreachable)
      )
    end
  end

  it 'resolves each constructor and instance call from a finite branch join' do
    source = <<~RUBY
      class Parent
        def initialize = :parent
        def perform = :parent
      end
      class First < Parent
        def perform = :first
      end
      class Second < Parent
        def initialize = :second
      end
      class Third < Parent
        def initialize = :third
        def perform = :third
      end
      target = if flag
                 First
               else
                 Second
               end
      target.new.perform
    RUBY

    with_project(files: { 'lib/branches.rb' => source }, config: { cache: { enabled: false } }) do |root|
      graph = graph_for_project(root)
      initialize_call = graph.call_sites.find { |site| site.message == 'initialize' }
      perform_call = graph.call_sites.find { |site| site.message == 'perform' }

      expect(graph.instantiated_classes).to contain_exactly('First', 'Second')
      expect(initialize_call&.metadata&.fetch('receiver_candidates')).to eq(%w[First Second])
      if initialize_call
        lookup = graph.method_lookup(initialize_call)
        expect(lookup).to be_complete
        expect(lookup.targets.map(&:symbol_id)).to contain_exactly('Parent#initialize', 'Second#initialize')
      end
      expect(graph.method_lookup(perform_call)).to be_complete
      expect(graph.method_lookup(perform_call).targets.map(&:symbol_id)).to contain_exactly('First#perform', 'Parent#perform')
    end
  end

  it 'retains custom new dispatch without inventing initialization or narrowing its return value' do
    source = <<~RUBY
      module CustomNew
        def new = Result.allocate
      end
      class FactoryBase
        extend CustomNew
      end
      class Factory < FactoryBase
        def initialize = :unused
        def perform = :wrong
      end
      class Result
        def perform = :made
      end
      FACTORY = Factory
      FACTORY.new.perform
    RUBY

    with_project(files: { 'bin/work' => "#!/usr/bin/env ruby\n#{source}" }, config: { cache: { enabled: false } }) do |root|
      graph = graph_for_project(root)
      new_call = graph.call_sites.find { |site| site.message == 'new' }
      initialize_call = graph.call_sites.find { |site| site.message == 'initialize' }
      perform_call = graph.call_sites.find { |site| site.message == 'perform' }

      expect(graph.method_lookup(new_call).targets.map(&:symbol_id)).to eq(['CustomNew#new'])
      expect(graph.method_lookup(initialize_call).targets).to be_empty
      expect(graph.cha_method_lookup(initialize_call).targets).to be_empty
      expect(graph.method_lookup(perform_call)).not_to be_complete
      expect(graph.method_lookup(perform_call).targets.map(&:symbol_id)).to include('Result#perform')
      expect(Necropsy.analyze(root: root).findings.map { |finding| finding.node.symbol_id }).to include('Factory#initialize')
    end
  end

  it 'links a scanned Class#new override while preserving a closer singleton override' do
    source = <<~RUBY
      #!/usr/bin/env ruby
      class Class
        def new = Result.allocate
      end
      class Factory
        def initialize = :not_called
        def perform = :wrong
      end
      class Specialized
        def self.new = Result.allocate
      end
      class Result
        def perform = :actual
      end
      FACTORY = Factory
      FACTORY.new.perform
      Specialized.new.perform
    RUBY

    with_project(files: { 'bin/work' => source }, config: { cache: { enabled: false } }) do |root|
      result = Necropsy.analyze(root: root)
      graph = result.graph
      calls = graph.call_sites
      targets_for = lambda do |message|
        calls.select { |site| site.message == message }.map do |site|
          graph.method_lookup(site).targets.map(&:symbol_id)
        end
      end

      expect(targets_for.call('new')).to eq([['Class#new'], ['Specialized.new']])
      expect(graph.resolve_call_site(calls.find { |site| site.message == 'new' }, rta: true).map(&:symbol_id)).to eq(['Class#new'])
      expect(targets_for.call('initialize')).to eq([[], []])
      expect(targets_for.call('perform')).to all(include('Result#perform'))
      expect(result.findings.map { |finding| finding.node.symbol_id }).not_to include('Class#new', 'Result#perform')
    end
  end

  it 'blocks removal across owners when an overridden new returns an unproven receiver' do
    source = <<~RUBY
      #!/usr/bin/env ruby
      class Factory
        def self.new = Result.allocate
        def perform = :not_called
      end
      class Result
        def perform = :actual_target
      end
      FACTORY = Factory
      FACTORY.new.perform
      Factory.new.perform
    RUBY
    configuration = { cache: { enabled: false }, resolution: { ambiguity_limit: 1 } }

    with_project(files: { 'bin/work' => source }, config: configuration) do |root|
      result = Necropsy.analyze(root: root)
      graph = result.graph
      perform_calls = graph.call_sites.select { |site| site.message == 'perform' }

      expect(perform_calls.map { |site| graph.cha_method_lookup(site).targets }).to eq([[], []])
      expect(result.findings.find { |finding| finding.node.symbol_id == 'Result#perform' }).to have_attributes(
        classification: :blocked
      )
      expect(graph.blockers).to include(have_attributes(kind: :unknown_dispatch, scope_kind: :message, scope_value: 'perform'))
    end
  end

  it 'resolves the real initializer when a branch can also call a custom new' do
    source = <<~RUBY
      class Ordinary
        def initialize = :ordinary
      end
      class Factory
        def self.new = nil
        def initialize = :unused
      end
      klass = flag ? Ordinary : Factory
      klass.new
    RUBY

    with_project(files: { 'lib/mixed.rb' => source }, config: { cache: { enabled: false } }) do |root|
      graph = graph_for_project(root)
      new_call = graph.call_sites.find { |site| site.message == 'new' }
      initialize_call = graph.call_sites.find { |site| site.message == 'initialize' }

      expect(graph.method_lookup(new_call).targets.map(&:symbol_id)).to eq(['Factory.new'])
      expect(initialize_call).not_to be_nil
      lookup = graph.cha_method_lookup(initialize_call) if initialize_call
      expect(lookup&.targets&.map(&:symbol_id)).to eq(['Ordinary#initialize'])
    end
  end

  it 'keeps the real initializer when the other constructor has unknown ancestry' do
    source = <<~RUBY
      class Ordinary
        protected def initialize = :ordinary
      end
      class Dynamic < dynamic_parent
        def initialize = :uncertain
      end
      klass = flag ? Ordinary : Dynamic
      klass.new
    RUBY

    with_project(files: { 'lib/dynamic.rb' => source }, config: { cache: { enabled: false } }) do |root|
      graph = graph_for_project(root)
      initialize_call = graph.call_sites.find { |site| site.message == 'initialize' }

      lookup = graph.cha_method_lookup(initialize_call)
      expect(lookup.status).to eq(:partial)
      expect(lookup.targets.map(&:symbol_id)).to contain_exactly('Ordinary#initialize', 'Dynamic#initialize')
    end
  end

  it 'keeps a local alias to a class outside scanned sources unproven' do
    source = <<~RUBY
      class Local
        def initialize = :local
        def perform = :local
      end
      klass = External
      klass.new.perform
    RUBY

    with_project(files: { 'lib/external.rb' => source }, config: { cache: { enabled: false } }) do |root|
      graph = graph_for_project(root)
      perform_call = graph.call_sites.find { |site| site.message == 'perform' }

      expect(graph.method_lookup(perform_call)).not_to be_complete
      expect(graph.call_sites.select { |site| site.message == 'initialize' }.flat_map do |site|
        graph.cha_method_lookup(site).targets
      end).to be_empty
    end
  end
end
