# frozen_string_literal: true

RSpec.describe Necropsy::LoadGraph do
  def root_for(graph, file)
    graph.nodes.fetch("file:#{file}")
  end

  it 'loads file bodies without turning dynamic method bodies into script entry points' do
    files = {
      'bin/tool' => <<~RUBY,
        #!/usr/bin/env ruby
        require_relative '../lib/helpers'
        require dynamic_path
        def receiver.hook = Helpers.from_hook
      RUBY
      'lib/helpers.rb' => <<~RUBY
        class Helpers
          def self.from_hook = support
          def self.from_block = support
          private_class_method def self.support = true
          define_method(action) { Helpers.from_block }
        end
      RUBY
    }
    with_project(files: files, config: { analysis: { load_roots: :all } }) do |root|
      report = Necropsy.analyze(root: root)
      graph = report.graph
      units = files.keys.map { |file| root_for(graph, file).graph_id }
      expect(graph.entry_points.select(&:runtime?).map(&:node_id).uniq).to match_array(units)
      expect(graph.observation.dig('load_graph', 'dynamic', 0, 'candidate_load_units')).to eq(2)
      expect(report.reachability.runtime_alive).to match_array(units)
      expect(graph.observation.dig('unrooted_load_units', 'count')).to eq(0)
      %w[Helpers.from_hook Helpers.from_block Helpers.support].each do |id|
        expect(graph.matching_blockers(id)).to include(have_attributes(kind: :uncertain_caller))
      end
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
    end
  end

  it 'does not report a method body as an unrooted top-level call' do
    with_project(files: { 'lib/setup.rb' => "def hook = Work.perform\n" }) do |root|
      graph = Necropsy.analyze(root: root).graph
      expect(graph.observation.dig('unrooted_load_units', 'count')).to eq(0)
    end
  end

  it 'retains possible calls inside a dynamic eval block without treating it as a separate file' do
    source = <<~RUBY
      #!/usr/bin/env ruby
      class Helpers
        def self.register = install
        private_class_method def self.install = true
      end
      provider.class_eval { Helpers.register }
    RUBY
    with_project(files: { 'bin/setup' => source }) do |root|
      report = Necropsy.analyze(root: root)
      graph = report.graph
      expect(report.reachability.runtime_alive).to eq([root_for(graph, 'bin/setup').graph_id])
      expect(graph.matching_blockers('Helpers.install')).to include(have_attributes(kind: :uncertain_caller))
    end
  end

  it 'resolves implicit calls inside dynamic definitions against the receiver of the eventual method' do
    source = <<~RUBY
      class Helpers
        def self.prepare = :unused
        private def prepare = run
        private def run = :active
        define_method(name) { prepare }
      end
    RUBY
    with_project(files: { 'lib/helpers.rb' => source }) do |root|
      report = Necropsy.analyze(root: root)
      expect(report.graph.matching_blockers('Helpers#run')).to include(have_attributes(kind: :uncertain_caller))
      expect(report.graph.matching_blockers('Helpers.prepare')).to be_empty
    end
  end

  it 'links literal relative, lib-path, and autoload references to stable file roots' do
    files = {
      'bin/tool' => "#!/usr/bin/env ruby\nrequire_relative '../lib/direct'\n",
      'lib/direct.rb' => "DIRECT = true\n",
      'lib/package/required.rb' => "REQUIRED = true\n",
      'lib/package/lazy.rb' => "LAZY = true\n",
      'lib/package/loader.rb' => "require 'package/required'\nautoload :Lazy, 'package/lazy'\n"
    }

    with_project(files: files, config: { cache: { enabled: false } }) do |root|
      project = project_for(root)
      graph = Necropsy::CallGraph.new(project.scan_result)

      described_class.new(graph: graph, project: project).apply

      expect(graph).to be_edge_present(root_for(graph, 'bin/tool').graph_id, root_for(graph, 'lib/direct.rb').graph_id)
      loader = root_for(graph, 'lib/package/loader.rb')
      expect(graph).to be_edge_present(loader.graph_id, root_for(graph, 'lib/package/required.rb').graph_id)
      expect(graph).to be_edge_present(loader.graph_id, root_for(graph, 'lib/package/lazy.rb').graph_id)
      expect(graph.observation.fetch('load_graph')).to include(
        'resolved_count' => 3,
        'unresolved_literal_count' => 0,
        'dynamic_count' => 0
      )

      graph.add_entry_point(root_for(graph, 'bin/tool').graph_id, :main_script, domain: :runtime)
      reachability = Necropsy::Reachability::Engine.new(graph).call
      described_class.record_unrooted_units(graph: graph, reachability: reachability)
      expect(graph.observation.dig('unrooted_load_units', 'units')).to include(
        include('file' => 'lib/package/loader.rb', 'top_level_calls' => contain_exactly('autoload', 'require'))
      )
      expect(graph.observation.dig('unrooted_load_units', 'units')).not_to include(include('file' => 'bin/tool'))
    end
  end

  it 'makes dynamic loads conservative only after their caller is reached and records a scoped blocker' do
    files = {
      'lib/loader.rb' => "class Loader\n  def run(path)\n    require path\n  end\nend\n",
      'lib/possible.rb' => "POSSIBLE = true\n",
      'spec/helper.rb' => "TEST_ONLY = true\n"
    }

    with_project(files: files, config: { cache: { enabled: false } }) do |root|
      project = project_for(root)
      graph = Necropsy::CallGraph.new(project.scan_result)
      caller = graph.definitions_for('Loader#run').fetch(0)

      described_class.new(graph: graph, project: project).apply

      expect(graph).to be_edge_present(caller.graph_id, root_for(graph, 'lib/possible.rb').graph_id)
      expect(graph).not_to be_edge_present(caller.graph_id, root_for(graph, 'spec/helper.rb').graph_id)
      expect(graph.blockers).to include(
        have_attributes(kind: :dynamic_load, scope_kind: :definition, scope_value: caller.graph_id)
      )
      expect(graph.observation.dig('load_graph', 'dynamic_count')).to eq(1)
    end
  end

  it 'does not classify arbitrary receiver methods as Ruby load primitives' do
    with_project(
      files: { 'lib/not_a_load.rb' => "loader.require 'package/target'\n" },
      config: { cache: { enabled: false } }
    ) do |root|
      scan = project_for(root).scan_result

      expect(scan.call_sites.find { |site| site.message == 'require' }.metadata).not_to have_key('load_reference')
    end
  end
end
