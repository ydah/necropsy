# frozen_string_literal: true

RSpec.describe Necropsy::LoadGraph do
  it 'resolves interpolated source-directory paths independently of the load path' do
    files = {
      'lib/package/loader.rb' => <<~'SOURCE',
        autoload :Lazy, "#{__dir__}/mixin/lazy"
        require "#{__dir__()}/required.rb"
        require_relative "#{__dir__}/../direct"
        require "#{__dir__}/missing"
      SOURCE
      'lib/package/mixin/lazy.rb' => "LAZY = true\n",
      'lib/package/required.rb' => "REQUIRED = true\n",
      'lib/required.rb' => "OTHER = true\n",
      'lib/direct.rb' => "DIRECT = true\n"
    }

    with_project(files: files, config: { cache: { enabled: false } }) do |root|
      project = project_for(root)
      graph = Necropsy::CallGraph.new(project.scan_result)
      described_class.new(graph: graph, project: project).apply

      observation = graph.observation.fetch('load_graph')
      expect(observation).to include('resolved_count' => 3, 'dynamic_count' => 0, 'unresolved_literal_count' => 1)
      expect(observation.fetch('resolved')).to contain_exactly(
        include('kind' => 'autoload', 'path' => 'lib/package/mixin/lazy', 'target_files' => ['lib/package/mixin/lazy.rb']),
        include('kind' => 'require', 'path' => 'lib/package/required.rb', 'target_files' => ['lib/package/required.rb']),
        include('kind' => 'require_relative', 'path' => 'lib/direct', 'target_files' => ['lib/direct.rb'])
      )
      target_files = graph.edges.map { |edge| graph.nodes.exact(edge.callee_id).file }
      expect(target_files).to contain_exactly('lib/package/mixin/lazy.rb', 'lib/package/required.rb', 'lib/direct.rb')
      loads = graph.edges.flat_map(&:evidences).to_h { |evidence| [evidence.metadata.fetch('load_kind'), evidence] }
      expect(loads.fetch('autoload')).to have_attributes(grade: :conservative, assumptions: ['autoload_constant_is_referenced'])
      expect(loads.fetch('require')).to have_attributes(grade: :exact, assumptions: [])
      expect(loads.fetch('require_relative')).to have_attributes(grade: :exact, assumptions: [])
      expect(observation.fetch('unresolved_literals')).to contain_exactly(include('path' => 'lib/package/missing'))
      expect(graph.blockers).not_to include(have_attributes(kind: :dynamic_load))
    end
  end

  it 'keeps runtime interpolation, explicit receivers, and paths escaping the project conservative' do
    files = {
      'lib/loader.rb' => <<~'SOURCE',
        require "#{__dir__}/#{name}"
        require "#{other.__dir__}/target"
        require "#{__dir__; alternate_directory}/target"
        require "#{__dir__}/../../target"
        require "#{__dir__}/target\0"
      SOURCE
      'lib/target.rb' => "TARGET = true\n"
    }

    with_project(files: files, config: { cache: { enabled: false } }) do |root|
      project = project_for(root)
      graph = Necropsy::CallGraph.new(project.scan_result)
      described_class.new(graph: graph, project: project).apply

      expect(graph.observation.fetch('load_graph')).to include('resolved_count' => 0, 'dynamic_count' => 5, 'unresolved_literal_count' => 0)
      expect(graph.blockers.count { |blocker| blocker.kind == :dynamic_load }).to eq(5)
    end
  end

  it 'appends .rb to dotted feature names for relative and load-path lookups' do
    files = {
      'bin/tool' => <<~'SOURCE',
        #!/usr/bin/env ruby
        require "#{__dir__}/../lib/worker.v1"
        require_relative '../lib/worker.v2'
        require 'worker.v3'
      SOURCE
      'lib/worker.v1.rb' => "class Worker; def self.run = true; end\nWorker.run\n",
      'lib/worker.v2.rb' => "V2 = true\n",
      'lib/worker.v3.rb' => "V3 = true\n"
    }
    with_project(files: files) do |root|
      report = Necropsy.analyze(root: root)
      expect(report.graph.observation.fetch('load_graph')).to include('resolved_count' => 3, 'dynamic_count' => 0)
      expect(report.reachability.runtime_alive).to include(report.graph.nodes.fetch('Worker.run').graph_id)
    end
  end

  it 'keeps implicit interpolation conservative when the project defines __dir__' do
    files = {
      'lib/a_loader.rb' => <<~'SOURCE',
        module Package
          autoload :Target, "#{__dir__}/target"
        end
      SOURCE
      'lib/target.rb' => "TARGET = true\n"
    }
    overrides = [
      "module Package; def self.__dir__ = ENV.fetch('PACKAGE_PATH'); end",
      "class Loader; def boot; define_singleton_method(:__dir__) { 'alt' }; end; end",
      "receiver.define_singleton_method(:__dir__, -> { 'alt' })",
      "class Object; define_method(name) { 'alt' }; end",
      "def __dir__ = ENV.fetch('PACKAGE_PATH')",
      "define_method(:__dir__) { ENV.fetch('PACKAGE_PATH') }",
      "Object.define_method(:__dir__) { ENV.fetch('PACKAGE_PATH') }",
      'alias __dir__ to_s'
    ]

    overrides.each do |override|
      root = create_project(files: files.merge('lib/z_override.rb' => override), config: { cache: { enabled: false } })
      project = project_for(root)
      graph = Necropsy::CallGraph.new(project.scan_result)
      described_class.new(graph: graph, project: project).apply

      expect(graph.observation.fetch('load_graph')).to include('resolved_count' => 0, 'dynamic_count' => 1)
      expect(graph.blockers).to include(have_attributes(kind: :dynamic_load))
    end
  end

  it 'resolves differently cased paths only when the file system identifies the same file' do
    files = {
      'bin/tool' => <<~'SOURCE',
        #!/usr/bin/env ruby
        require "#{__dir__}/../lib/Worker"
      SOURCE
      'lib/worker.rb' => "class Worker; def self.run = true; end\nWorker.run\n"
    }
    with_project(files: files) do |root|
      report = Necropsy.analyze(root: root)
      graph = report.graph
      same_file = File.identical?(File.join(root, 'lib/Worker.rb'), File.join(root, 'lib/worker.rb'))
      expect(graph.observation.dig('load_graph', 'resolved_count')).to eq(same_file ? 1 : 0)
      expect(report.reachability.runtime_alive.include?(graph.nodes.fetch('Worker.run').graph_id)).to eq(same_file)
    end
  end

  it 'does not follow skipped symlinks to find a spelling of a file' do
    with_project(files: { 'lib/loader.rb' => "require_relative 'linked'\n", 'lib/real.rb' => "REAL = true\n" }) do |root|
      File.symlink('real.rb', File.join(root, 'lib/linked.rb'))
      graph = Necropsy.analyze(root: root).graph
      expect(graph.observation.dig('load_graph', 'resolved_count')).to eq(0)
    end
  end

  it 'keeps generated names on the calling instance conservative without affecting other class bodies' do
    files = {
      'lib/loader.rb' => <<~'SOURCE',
        class Loader
          define_method(name) { 'alt' }
          def load_feature
            require "#{__dir__}/thing"
          end
        end
        module Other
          autoload :Thing, "#{__dir__}/thing"
        end
      SOURCE
      'lib/thing.rb' => "class Thing; end\n"
    }
    with_project(files: files) do |root|
      loads = Necropsy.analyze(root: root).graph.observation.fetch('load_graph')
      expect(loads.fetch('dynamic')).to contain_exactly(include('kind' => 'require'))
      expect(loads.fetch('resolved')).to contain_exactly(include('kind' => 'autoload'))
    end
  end

  it 'keeps full graph reports serializable for invalid bytes in load paths' do
    source = <<~'SOURCE'
      require "#{__dir__}/bad\xff"
      require_relative "more\xff"
    SOURCE
    with_project(files: { 'lib/loader.rb' => source }) do |root|
      report = Necropsy.analyze(root: root)
      expect(report.graph.observation.dig('load_graph', 'dynamic_count')).to eq(2)
      expect { JSON.parse(report.to_json(include_graph: true)) }.not_to raise_error
    end
  end

  [
    [%(define_method(:"\#{name}=") { |value| value }), 1],
    [%(send(:define_method, "get_\#{name}") { 1 }), 1],
    [%(receiver.define_singleton_method(:"\#{name}_dir__") { 1 }), 0],
    [%(define_method(:"__\#{name}__") { 1 }), 0],
    ['define_method(name) { 1 }', 0]
  ].each do |definition, resolved|
    it "checks whether #{definition} could override __dir__" do
      files = {
        'lib/loader.rb' => %(require "\#{__dir__}/target"),
        'lib/target.rb' => "TARGET = true\n",
        'lib/macros.rb' => "module Macros; def install(name); #{definition}; end; end"
      }
      with_project(files: files, config: { cache: { enabled: false } }) do |root|
        project = project_for(root)
        graph = Necropsy::CallGraph.new(project.scan_result)
        described_class.new(graph: graph, project: project).apply

        expect(graph.observation.fetch('load_graph')).to include('resolved_count' => resolved, 'dynamic_count' => 1 - resolved)
      end
    end
  end

  it 'does not assume a redefined macro passes the generated name through unchanged' do
    files = {
      'lib/loader.rb' => <<~'RUBY',
        module Macros
          def install(name)
            define_method(:"#{name}=") { ENV.fetch('DIR') }
          end
        end
        class Loader
          extend Macros
          def self.define_method(name, &block) = super(name.to_s.delete_suffix('='), &block)
          install(:__dir__)
          def boot
            require "#{__dir__}/target"
          end
        end
      RUBY
      'lib/target.rb' => "TARGET = true\n"
    }
    with_project(files: files, config: { cache: { enabled: false } }) do |root|
      project = project_for(root)
      graph = Necropsy::CallGraph.new(project.scan_result)
      described_class.new(graph: graph, project: project).apply
      expect(graph.observation.fetch('load_graph')).to include('resolved_count' => 0, 'dynamic_count' => 1)
    end
  end

  [
    <<~'RUBY',
      def self.singleton_method_added(name)
        singleton_class.alias_method(:__dir__, name) if name == :get_dir
      end
      name = :dir
      define_singleton_method(:"get_#{name}") { ENV.fetch('DIR') }
    RUBY
    <<~'RUBY',
      def self.send(macro, name, &block)
        __send__(macro, :__dir__, &block)
      end
      name = :dir
      send(:define_singleton_method, :"get_#{name}") { ENV.fetch('DIR') }
    RUBY
    <<~RUBY
      public_send(:define_singleton_method, :__dir__) { ENV.fetch('DIR') }
    RUBY
  ].each do |definition|
    it "keeps source-directory loads dynamic after #{definition.lines.first.strip}" do
      source = <<~RUBY
        class Loader
          #{definition}
          require "\#{__dir__}/target"
        end
      RUBY
      files = { 'lib/loader.rb' => source, 'lib/target.rb' => "TARGET = true\n" }
      with_project(files: files, config: { cache: { enabled: false } }) do |root|
        project = project_for(root)
        graph = Necropsy::CallGraph.new(project.scan_result)
        described_class.new(graph: graph, project: project).apply
        expect(graph.observation.fetch('load_graph')).to include('resolved_count' => 0, 'dynamic_count' => 1)
      end
    end
  end
end
