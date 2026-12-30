# frozen_string_literal: true

RSpec.describe Necropsy::Graph::RubyDispatch do
  it 'refreshes the test lookup cache for dynamic ancestry changes' do
    target = node('Mixin#call', owner: 'Mixin')
    site = call_site(caller_id: 'Caller#run', message: 'call', receiver_kind: :instance, receiver_name: 'Service',
                     test: true, metadata: { 'receiver_value_fact' => Necropsy::ValueFact.instance_types(['Service']).to_h })
    graph = graph_with(
      nodes: [node('Caller#run', owner: 'Caller'), target], call_sites: [site],
      class_infos: [class_info('Service').with(test_relations: { 'prepends' => ['Mixin'] }), class_info('Mixin', kind: :module)]
    )
    blocker = Necropsy::Blocker.new(
      kind: :dynamic_ancestry, scope_kind: :owner, scope_value: 'Service',
      source: :spec, reason: 'The included module is selected at runtime', metadata: { 'caller_domain' => 'test' }
    )
    expect(graph.method_lookup(site)).to be_complete
    graph.add_blocker(blocker)
    expect(graph.method_lookup(site)).not_to be_complete
    graph.send(:remove_blockers_matching, validate_retained: false) { |removed| removed == blocker }
    expect(graph.method_lookup(site)).to be_complete
  end

  it 'reconsiders cached lookups when an analyzer reports dynamic ancestry' do
    caller = node('Caller#run', owner: 'Caller')
    target = node('Service#call', owner: 'Service')
    mixin = node('Mixin#call', owner: 'Mixin')
    site = call_site(caller_id: caller.id, message: 'call', receiver_kind: :instance, receiver_name: 'Service')
    graph = graph_with(
      nodes: [caller, target, mixin], call_sites: [site],
      class_infos: [class_info('Service'), class_info('Mixin', kind: :module)]
    )
    blocker = Necropsy::Blocker.new(
      kind: :dynamic_ancestry, scope_kind: :owner, scope_value: %w[Service Elsewhere],
      source: :spec, reason: 'The included module is selected at runtime'
    )

    expect(graph.method_lookup(site)).to be_complete
    graph.apply_result(analyzer_result(blockers: [blocker]))

    lookup = graph.method_lookup(site)
    expect(lookup.status).to eq(:partial)
    expect(lookup.targets).to contain_exactly(target, mixin)

    graph.send(:remove_blockers_matching, validate_retained: false) { |removed| removed == blocker }

    expect(graph.method_lookup(site)).to have_attributes(status: :complete, targets: [target])
  end

  it 'applies owner and global constructor mutations in the call site domain' do
    target = node('Child#initialize', owner: 'Child', visibility: :private)
    site = call_site(
      caller_id: 'Caller.run', message: 'initialize', receiver_kind: :instance, receiver_name: 'Child',
      metadata: { 'implicit_from' => 'new', 'implicit_private_dispatch' => true }
    )
    test_site = site.with(test: true)
    graph = graph_with(nodes: [target], class_infos: [class_info('Parent'), class_info('Child', superclass: 'Parent')])
    blocker = Necropsy::Blocker.new(
      kind: :variable_eval, scope_kind: :owner, scope_value: %w[Parent Elsewhere],
      source: :spec, reason: 'Eval can replace new', metadata: { 'caller_domain' => 'test' }
    )

    expect(graph.method_lookup(test_site)).to be_complete
    graph.add_blocker(blocker)

    expect(graph.method_lookup(site)).to be_complete
    expect(graph.method_lookup(test_site)).to have_attributes(status: :partial, targets: [target])

    graph.send(:remove_blockers_matching) { |removed| removed == blocker }
    expect(graph.method_lookup(test_site)).to be_complete

    graph.add_blocker(blocker.with(kind: :unsupported_refinement, scope_kind: :global, scope_value: '*', metadata: {}))
    expect(graph.method_lookup(site)).to have_attributes(status: :partial, targets: [target])
  end

  it 'resolves a constructor without copying the full blocker list' do
    target = node('Service#initialize', owner: 'Service', visibility: :private)
    site = call_site(
      caller_id: 'Caller.run', message: 'initialize', receiver_kind: :instance, receiver_name: 'Service',
      metadata: { 'implicit_from' => 'new', 'implicit_private_dispatch' => true }
    )
    blocker = Necropsy::Blocker.new(
      kind: :partial_dispatch, scope_kind: :message, scope_value: 'missing',
      source: :spec, reason: 'Unrelated call could not be resolved'
    )
    graph = graph_with(nodes: [target], class_infos: [class_info('Service')], semantic_blockers: [blocker])

    expect(graph).not_to receive(:blockers)
    expect(graph.method_lookup(site)).to have_attributes(status: :complete, targets: [target])
  end

  it 'reuses implicit method tables across blocker matches for distinct definitions' do
    first = node('Host#first', owner: 'Host', visibility: :private)
    second = node('Host#second', owner: 'Host', visibility: :private)
    unrelated = node('Other#first', owner: 'Other', visibility: :private)
    infos = [
      class_info('Host', extends: ['Extension']), class_info('Other'),
      class_info('Extension', kind: :module, includes: ['Checks']), class_info('Checks', kind: :module)
    ]
    blocker = Necropsy::Blocker.new(
      kind: :method_presence, scope_kind: :owner, scope_value: ['Checks'], source: :spec, reason: 'Checks method visibility',
      metadata: { 'receiver_kind' => 'instance', 'inherit' => true, 'method_table_self' => 'instance_method', 'visibilities' => ['private'] }
    )
    graph = graph_with(nodes: [first, second, unrelated], class_infos: infos, semantic_blockers: [blocker])

    expect(graph.class_infos).to receive(:each_key).at_most(:once).and_call_original
    expect(graph.matching_blockers(first)).to eq([blocker])
    expect(graph.matching_blockers(second)).to eq([blocker])
    expect(graph.matching_blockers(unrelated)).to be_empty
  end

  it 'uses the current instance lookup chain after graph definitions change' do
    first = node('First#call', owner: 'First')
    second = node('Second#call', owner: 'Second')
    site = call_site(caller_id: 'Caller#run', message: 'call', receiver_kind: :instance, receiver_name: 'Child')
    graph = graph_with(
      nodes: [first],
      class_infos: [class_info('First'), class_info('Second'), class_info('Child', superclass: 'First')]
    )

    expect(graph.method_lookup(site).targets).to eq([first])

    graph.class_infos['Child'] = class_info('Child', superclass: 'Second')
    graph.add_node(second)

    expect(graph.method_lookup(site).targets).to eq([second])
  end

  it 'owns concrete Ruby lookup while CallGraph remains the facade' do
    caller = node('Caller#run', owner: 'Caller', name: 'run')
    target = node('Service#call', owner: 'Service', name: 'call')
    site = call_site(
      caller_id: caller.id,
      message: 'call',
      receiver_kind: :instance,
      receiver_name: 'Service',
      metadata: { 'receiver_candidates' => ['Service'] }
    )
    graph = graph_with(nodes: [caller, target], call_sites: [site], class_infos: [class_info('Service')])
    dispatch = described_class.new(graph)

    expect(dispatch.method_lookup(site).targets).to eq([target])
    expect(graph.method_lookup(site)).to eq(dispatch.method_lookup(site))
    expect(graph.instance_variable_get(:@dispatch)).to be_a(described_class)
    expect(graph.instance_variable_get(:@dispatch)).not_to equal(dispatch)
  end

  it 'stops at the first unconditional method after conditional overrides' do
    nodes = %w[Child Parent Base].map { |owner| node("#{owner}#run", owner: owner) }
    classes = [class_info('Child', superclass: 'Parent'), class_info('Parent', superclass: 'Base'), class_info('Base')]
    site = call_site(caller_id: 'Main#call', message: 'run', receiver_kind: :instance, receiver_name: 'Child')
    signatures = { 'Child#run' => { 'conditional_definition' => true } }
    graph = graph_with(nodes: nodes, class_infos: classes, method_signatures: signatures)

    lookup = graph.method_lookup(site)
    expect(lookup.status).to eq(:partial)
    expect(lookup.targets.map(&:symbol_id)).to contain_exactly('Child#run', 'Parent#run')
  end
end
