# frozen_string_literal: true

RSpec.describe Necropsy::AstScanner::FileScanner do
  it 'owns per-file parsing, root setup, and visitor orchestration' do
    with_project(files: { 'lib/example.rb' => "class Example; def run; end; end\n" }) do |root|
      project = project_for(root)
      file = File.join(root, 'lib/example.rb')
      state = Struct.new(:file_statuses).new({})
      root_node = instance_double(Necropsy::Node, graph_id: 'root-graph-id')
      emitter = instance_double(Necropsy::AstScanner::DefinitionEmitter)
      flow_result = instance_double(Proc)
      visitor = instance_double(Proc)

      expect(emitter).to receive(:emit).with(
        hash_including(
          symbol_id: 'file:lib/example.rb',
          kind: :block_entry,
          defined_via: :file
        )
      ).and_return(root_node)
      expect(flow_result).to receive(:call) do |node, context|
        expect(node).to be_a(Prism::ProgramNode)
        expect(context.current_caller_id).to eq('root-graph-id')
        :flow
      end
      expect(visitor).to receive(:call) do |node, context|
        expect(node).to be_a(Prism::ProgramNode)
        expect(context.flow_result).to eq(:flow)
      end

      described_class.new(
        project: project,
        file: file,
        state: state,
        definition_emitter: emitter,
        flow_result: flow_result,
        visit: visitor,
        record_parse_errors: ->(*) { raise 'unexpected parse error' },
        record_source_failure: ->(*) { raise 'unexpected source failure' }
      ).scan

      expect(state.file_statuses).to eq('lib/example.rb' => :complete)
    end
  end
end

RSpec.describe Necropsy::AstScanner::CallSiteEmitter do
  it 'owns deterministic call-site identity allocation and ledger append' do
    state_class = Struct.new(:call_sites, :call_site_ordinals)
    state = state_class.new([], Hash.new(0))
    context = Necropsy::AstScanner::Context.new(relative_file: 'lib/example.rb', test: false)
    source_node = Prism.parse("run\n").value.statements.body.first
    emitter = described_class.new(state: state)

    sites = 2.times.map do
      emitter.emit(
        source_node: source_node,
        context: context,
        role: :call,
        message: :run,
        receiver_kind: :implicit,
        caller_id: 'file:lib/example.rb',
        append: true
      )
    end

    expect(sites.map(&:call_site_id).uniq.length).to eq(2)
    expect(state.call_sites).to eq(sites)
  end
end

RSpec.describe Necropsy::AstScanner::RubySemantics do
  it 'counts positional arguments after a send selector and tracks incomplete keyword splats' do
    semantics = described_class.new(state: nil, record_semantic_blocker: ->(*) { raise 'unexpected blocker' })
    arguments = Prism.parse('send(:run, 1, {hash: 2}, z: 3, **options, a: 4)').value.statements.body.first.arguments.arguments
    expect(semantics.call_arguments(arguments, offset: 1)).to eq('complete' => false, 'positional_count' => 2, 'keywords' => %w[a z])
    expect(semantics.call_arguments(arguments.take(1), offset: 1)).to eq('complete' => true, 'positional_count' => 0, 'keywords' => [])
  end

  it 'owns syntax-level facts independently from the scanner coordinator' do
    state = Struct.new(:class_data).new({})
    semantics = described_class.new(state: state, record_semantic_blocker: ->(*) { raise 'unexpected blocker' })
    node = Prism.parse('Thing').value.statements.body.first

    expect(semantics.constant_name(node)).to eq('Thing')
    expect(semantics.constant_candidates('Thing', ['Outer'])).to eq(['Outer::Thing', 'Thing'])
  end
end

RSpec.describe Necropsy::AstScanner::DslRules do
  it 'owns framework and DSL macro handling behind the scanner coordinator' do
    with_project(files: { 'lib/example.rb' => "class Example; end\n" }) do |root|
      project = project_for(root)
      scanner = Necropsy::AstScanner.new(project: project, files: [])

      expect(scanner.send(:dsl_rules)).to be_a(described_class)
    end
  end
end

RSpec.describe Necropsy::AstScanner::DefinitionEmitter do
  it 'owns deterministic definition identity allocation and ledger append' do
    state_class = Struct.new(:nodes, :definition_ordinals)
    state = state_class.new([], Hash.new(0))
    context = Necropsy::AstScanner::Context.new(relative_file: 'lib/example.rb', test: false, visibility: :public)
    source_node = Prism.parse("def run; end\n").value.statements.body.first
    emitter = described_class.new(state: state)

    definitions = 2.times.map do
      emitter.emit(
        symbol_id: 'Example#run',
        kind: :instance_method,
        source_node: source_node,
        context: context,
        defined_via: :def,
        owner: 'Example',
        name: 'run'
      )
    end

    expect(definitions.map(&:ordinal)).to eq([1, 2])
    expect(definitions.map(&:graph_id).uniq.length).to eq(2)
    expect(state.nodes).to eq(definitions)
  end
end
