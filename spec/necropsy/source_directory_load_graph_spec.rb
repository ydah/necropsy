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
end
