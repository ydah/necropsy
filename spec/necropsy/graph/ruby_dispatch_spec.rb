# frozen_string_literal: true

RSpec.describe Necropsy::Graph::RubyDispatch do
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
      kind: :dynamic_ancestry, scope_kind: :owner, scope_value: 'Service',
      source: :spec, reason: 'The included module is selected at runtime'
    )

    expect(graph.method_lookup(site)).to be_complete
    graph.apply_result(analyzer_result(blockers: [blocker]))

    lookup = graph.method_lookup(site)
    expect(lookup.status).to eq(:partial)
    expect(lookup.targets).to contain_exactly(target, mixin)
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
end
