# frozen_string_literal: true

RSpec.describe 'Aliases of class constructors' do
  def analyze_constructors(source)
    with_project(files: { 'bin/work' => "#!/usr/bin/env ruby\n#{source}" }, config: { cache: { enabled: false } }) do |root|
      result = Necropsy.analyze(root: root)
      alive = result.reachability.runtime_alive.map { |id| result.graph.nodes.fetch(id).symbol_id }
      yield alive, result
    end
  end

  it 'reaches the private initializer body through alias_method only when the alias is called' do
    source = <<~RUBY
      class Job
        class << self
          alias_method :build, :new
        end

        private def initialize = setup
        private def setup = :ready
      end
      class Unused
        class << self
          alias_method :build, :new
        end

        private def initialize = setup
        private def setup = :unused
      end
      Job.build
    RUBY

    analyze_constructors(source) do |alive, result|
      expect(alive).to include('Job.build', 'Job#initialize', 'Job#setup')
      expect(result.findings.map { |finding| finding.node.symbol_id }).to include('Unused#initialize', 'Unused#setup')
    end
  end

  it 'binds an alias to the constructor available before a singleton new override on the same line' do
    source = <<~RUBY
      class Job
        class << self
          alias build new; def new = build
        end

        private def initialize = setup
        private def setup = :ready
      end
      Job.new
    RUBY

    analyze_constructors(source) do |alive, result|
      expect(alive).to include('Job.new', 'Job.build', 'Job#initialize', 'Job#setup')
      expect(result.graph.edges_from('Job.build').keys).not_to include(result.graph.nodes.fetch('Job.new').graph_id)
    end
  end

  it 'records aliases on an explicit singleton class and accepts literal string names' do
    source = <<~RUBY
      class Job
        singleton_class.alias_method :build, :new
        private def initialize = prepare
        private def prepare = :ready
      end
      class Task
        private def initialize = :ready
      end
      module Setup
        Task.singleton_class.alias_method 'create', 'new'
      end
      [Job.build, Task.create]
    RUBY

    scope = Module.new
    expect(scope.module_eval(source).map(&:class)).to eq([scope::Job, scope::Task])
    analyze_constructors(source) do |alive, result|
      expect(alive).to include('Job.build', 'Task.create', 'Job#initialize', 'Job#prepare', 'Task#initialize')
      expect(result.graph.method_nodes.map(&:symbol_id)).not_to include('Job#build', 'Setup#create')
    end
  end

  it 'reaches a Data.define initializer through a private constructor alias' do
    source = <<~RUBY
      Job = Data.define(:value) do
        class << self
          alias_method :data_new, :new
          def new(value) = data_new(value)
          private :data_new
        end

        def initialize(value)
          super(value: convert(value))
        end

        private def convert(value) = value.to_s
      end
      Job.new(1)
    RUBY

    analyze_constructors(source) do |alive, _result|
      expect(alive).to include('Job.data_new', 'Job#initialize', 'Job#convert')
    end
  end

  it 'reaches the initializer defined by the subclass of the owner of a constructor alias' do
    source = <<~RUBY
      class Parent
        class << self
          alias build new
        end
      end
      class Job < Parent
        private def initialize = setup
        private def setup = :ready
      end
      Job.build
    RUBY

    analyze_constructors(source) do |alive, _result|
      expect(alive).to include('Parent.build', 'Job#initialize', 'Job#setup')
    end
  end

  it 'preserves local and inherited custom constructors bound to aliases' do
    source = <<~RUBY
      class Parent
        def self.new = Other.allocate
      end
      class Job < Parent
        class << self
          alias build new
        end

        private def initialize = setup
        private def setup = :unused
      end
      Local = Data.define(:value) do
        class << self
          def new = Other.allocate
          alias_method :build, :new
        end

        def initialize = :unused
      end
      class Other; end
      Job.build
      Local.build
    RUBY

    analyze_constructors(source) do |alive, _result|
      expect(alive).to include('Parent.new', 'Local.new')
      expect(alive).not_to include('Job#initialize', 'Job#setup', 'Local#initialize')
    end
  end

  it 'preserves a scanned Class#new override bound to an alias' do
    source = <<~RUBY
      class Class
        def new = Other.allocate
      end
      class Job
        class << self
          alias build new
        end

        private def initialize = setup
        private def setup = :unused
      end
      class Other; end
      Job.build
    RUBY

    analyze_constructors(source) do |alive, _result|
      expect(alive).to include('Class#new')
      expect(alive).not_to include('Job#initialize', 'Job#setup')
    end
  end

  it 'still reaches initialization after a later override of Class#new' do
    source = <<~RUBY
      class Job
        class << self
          alias build new
        end

        private def initialize = setup
        private def setup = :ready
      end
      class Class
        def new = :override
      end
      Job.build
    RUBY

    analyze_constructors(source) do |alive, _result|
      expect(alive).to include('Job#initialize', 'Job#setup')
      expect(alive).not_to include('Class#new')
    end
  end
end
