# frozen_string_literal: true

RSpec.describe Necropsy::CallGraph do
  it 'keeps the first physical definition both at initialization and during later additions' do
    original = node('Job#run', owner: 'Job')
    duplicate = original.with(line: 2, end_line: 2)
    graph = graph_with(nodes: [original, duplicate])
    expect(graph.nodes.exact(original.graph_id)).to equal(original)
    expect(graph.add_node(duplicate)).to equal(original)
    expect(graph.definitions_for('Job#run')).to eq([original])
  end

  it 'caches singleton lookup chains and invalidates them when definitions change' do
    graph = graph_with(
      nodes: [node('Child.run', owner: 'Child', name: 'run', kind: :singleton_method)],
      class_infos: [class_info('Parent'), class_info('Child', superclass: 'Parent')]
    )
    first = graph.send(:singleton_lookup_entries, 'Child')
    expect(graph.send(:singleton_lookup_entries, 'Child')).to equal(first)
    graph.add_node(node('Child.other', owner: 'Child', name: 'other', kind: :singleton_method))
    expect(graph.send(:singleton_lookup_entries, 'Child')).not_to equal(first)
  end

  it 'bounds reverse subclass traversal when invalid source ancestry is cyclic' do
    graph = graph_with(
      nodes: [],
      class_infos: [class_info('First', superclass: 'Second'), class_info('Second', superclass: 'First')]
    )

    expect(graph.descendants_of('First')).to contain_exactly('First', 'Second')
  end

  def unresolved_blocker(message:, scope_kind: :message, scope_value: message, domain: :runtime,
                         receiver_kind: :unknown, caller_kind: :instance_method, original_message: nil,
                         include_private: nil, scope_match: :exact)
    metadata = {
      'message' => message,
      'caller_domain' => domain.to_s,
      'receiver_kind' => receiver_kind.to_s,
      'caller_kind' => caller_kind.to_s,
      'original_message' => original_message,
      'scope_match' => scope_match.to_s,
      'file' => 'app/router.rb',
      'line' => 8
    }
    metadata['include_private'] = include_private unless include_private.nil?
    Necropsy::Blocker.new(
      kind: :unknown_dispatch,
      scope_kind: scope_kind,
      scope_value: scope_value,
      source: :name_resolution,
      reason: 'target set is incomplete',
      suggested_action: :review_receiver_flow,
      metadata: metadata
    )
  end

  def scope_blocker(scope_kind, scope_value, scope_match: :exact)
    Necropsy::Blocker.new(
      kind: :unknown_dispatch,
      scope_kind: scope_kind,
      scope_value: scope_value,
      source: :spec,
      reason: 'scope is unresolved',
      metadata: { 'caller_domain' => 'runtime', 'scope_match' => scope_match.to_s }
    )
  end

  it 'deduplicates entry points and ignores unknown nodes' do
    graph = graph_with(nodes: [node('Sample#run')])

    graph.add_entry_point('Sample#run', :main_script)
    graph.add_entry_point('Sample#run', :main_script)
    graph.add_entry_point('Missing#run', :main_script)

    expect(graph.entry_points.map(&:node_id)).to eq(['Sample#run'])
  end

  it 'preserves entry point order and compares evidence by value' do
    graph = graph_with(nodes: [node('Sample#run'), node('Sample#stop')])

    graph.add_entry_point('Sample#run', :main_script, evidence: { 'count' => 1 })
    graph.add_entry_point('Sample#stop', :main_script)
    graph.add_entry_point('Sample#run', :main_script, evidence: { 'count' => 1.0 })
    graph.add_entry_point('Sample#run', :main_script, domain: :external, evidence: { 'count' => 1 })
    graph.add_entry_point('Sample#run', :main_script, evidence: { 'count' => 2 })

    roots = graph.entry_points.map { |entry| [entry.node_id, entry.domain, entry.evidence['count']] }
    expected = [
      ['Sample#run', :runtime, 1],
      ['Sample#stop', :runtime, nil],
      ['Sample#run', :external, 1],
      ['Sample#run', :runtime, 2]
    ]
    expect(roots).to eql(expected)
  end

  it 'deduplicates against a modified entry point array from a frozen store' do
    graph = graph_with(nodes: [node('Sample#run'), node('Sample#stop')])
    graph.add_entry_point('Sample#run', :main_script)
    entries = graph.store.freeze.entry_points
    entries[0] = Necropsy::Root.new('Sample#stop', :main_script)

    graph.add_entry_point('Sample#stop', :main_script)
    graph.add_entry_point('Sample#run', :main_script)

    expect(graph.entry_points).to equal(entries)
    expect(entries.map(&:node_id)).to eq(['Sample#stop', 'Sample#run'])
  end

  it 'deduplicates entry points after applying an analyzer result' do
    graph = graph_with(nodes: [node('Sample#run'), node('Sample#stop')])
    graph.add_entry_point('Sample#run', :main_script)
    graph.apply_result(analyzer_result)

    graph.add_entry_point('Sample#run', :main_script)
    graph.add_entry_point('Sample#stop', :main_script)

    expect(graph.entry_points.map(&:node_id)).to eq(['Sample#run', 'Sample#stop'])
  end

  it 'observes external edits even when the entry point list was exposed empty' do
    graph = graph_with(nodes: [node('Sample#run'), node('Sample#stop')])
    entries = graph.entry_points
    graph.add_entry_point('Sample#run', :main_script)
    entries.clear
    graph.add_entry_point('Sample#run', :main_script)
    entries << Necropsy::Root.new('Sample#stop', :main_script)
    graph.apply_result(analyzer_result)
    graph.add_entry_point('Sample#stop', :main_script)

    expect(graph.entry_points.map(&:node_id)).to eq(['Sample#run', 'Sample#stop'])
  end

  it 'applies analyzer results only for known graph nodes' do
    caller = node('Sample#caller', name: 'caller')
    callee = node('Sample#callee', name: 'callee')
    graph = graph_with(nodes: [caller, callee])
    result = analyzer_result(
      edge_evidences: [
        Necropsy::EdgeEvidence.new(caller_id: caller.id, callee_id: callee.id, evidence: evidence),
        Necropsy::EdgeEvidence.new(caller_id: caller.id, callee_id: 'Missing#callee', evidence: evidence)
      ],
      alive_evidences: [
        Necropsy::AliveEvidence.new(node_id: callee.id, evidence: evidence(kind: :alive)),
        Necropsy::AliveEvidence.new(node_id: 'Missing#alive', evidence: evidence(kind: :alive))
      ],
      uncertainties: { caller.id => ['dynamic dispatch'] },
      observation: { 'coverage' => { 'days' => 10 }, 'trace' => { 'requests' => 2 } }
    )

    expect { graph.apply_result(result) }.to output(
      /matched 1 of 2 dynamic node IDs.*fully matched 1 of 2 dynamic edges; partially matched 1; unmatched 0/m
    ).to_stderr

    expect(graph.edges.map { |edge| [edge.caller_id, edge.callee_id] }).to eq([[caller.id, callee.id]])
    expect(graph.dynamic_alive?(callee.id)).to eq(true)
    expect(graph.dynamic_alive?('Missing#alive')).to eq(false)
    expect(graph.uncertainties(caller.id)).to include('dynamic dispatch')
    expect(graph.observation).to include('coverage' => { 'days' => 10 }, 'trace' => { 'requests' => 2 })
    expect(graph.dynamic_evidence_diagnostic).to include(
      'attempted' => { 'nodes' => 2, 'edges' => 2 },
      'matched' => { 'nodes' => 1, 'edges' => 1 },
      'partially_matched' => { 'nodes' => 0, 'edges' => 1 },
      'unmatched' => { 'nodes' => 1, 'edges' => 0 },
      'unmatched_samples' => {
        'nodes' => ['Missing#alive'],
        'edges' => ['Sample#caller -> Missing#callee (unmatched callee: Missing#callee)']
      }
    )
  end

  it 'applies analyzer results atomically when validation fails after an edge is staged' do
    caller = node('Sample#caller', name: 'caller')
    callee = node('Sample#callee', name: 'callee')
    graph = graph_with(nodes: [caller, callee])
    result = analyzer_result(
      edge_evidences: [edge_evidence(caller.id, callee.id, evidence)]
    ).with(uncertainties: 1)
    original = graph.to_h

    expect { graph.apply_result(result) }.to raise_error(NoMethodError)
    expect(graph.to_h).to eq(original)
  end

  it 'registers derived calls in order and ignores exact duplicates even when an ID is ambiguous' do
    first = call_site(caller_id: 'Sample#run', message: 'render', call_site_id: 'call:v1:ambiguous')
    second = first.with(line: 2)
    third = call_site(caller_id: 'Sample#run', message: 'render', line: 3)
    fourth = call_site(caller_id: 'Sample#run', message: 'render', line: 4)
    graph = graph_with(nodes: [node('Sample#run')], call_sites: [first, second])
    result = analyzer_result(derived_call_sites: [second.with(line: 2), third, fourth, third.with(line: 3)])
    expect(graph.call_sites_for_message('render')).to eq([first, second])
    expect(graph.call_sites_for_caller('Sample#run')).to eq([first, second])

    2.times { graph.apply_result(result) }

    expect(graph.call_sites).to eq([first, second, third, fourth])
    expect(graph.call_sites_for_message('render')).to eq([first, second, third, fourth])
    expect(graph.call_sites_for_caller('Sample#run')).to eq([first, second, third, fourth])
  end

  it 'registers derived calls without reading scanned call site IDs again' do
    scanned = instance_double(Necropsy::CallSite, call_site_id: 'call:v1:scanned')
    derived = call_site(caller_id: 'Sample#run', message: 'write')
    graph = graph_with(nodes: [node('Sample#run')], call_sites: [scanned])
    expect(scanned).not_to receive(:call_site_id)

    graph.apply_result(analyzer_result(derived_call_sites: [derived]))

    expect(graph.call_sites).to eq([scanned, derived])
  end

  it 'rolls back a derived call and its index entry when a later call conflicts' do
    original = call_site(caller_id: 'Sample#run', message: 'render')
    derived = call_site(caller_id: 'Sample#run', message: 'write')
    replacement = derived.with(line: 2)
    graph = graph_with(nodes: [node('Sample#run')], call_sites: [original])
    expect(graph.call_sites_for_message('write')).to be_empty

    expect { graph.apply_result(analyzer_result(derived_call_sites: [derived, replacement])) }.to raise_error(
      Necropsy::Error, "Conflicting derived call site identity: #{derived.call_site_id}"
    )
    expect(graph.call_sites).to eq([original])
    expect(graph.call_sites_for_message('write')).to be_empty

    graph.apply_result(analyzer_result(derived_call_sites: [replacement]))

    expect(graph.call_sites_for_message('write')).to eq([replacement])
  end

  it 'resolves calls by receiver kind and RTA instantiated classes' do
    caller = node('Caller#run', owner: 'Caller', name: 'run')
    base = node('Base#render', owner: 'Base', name: 'render')
    child = node('Child#render', owner: 'Child', name: 'render')
    unused = node('Unused#render', owner: 'Unused', name: 'render')
    site = call_site(
      caller_id: caller.id,
      message: 'render',
      receiver_kind: :instance,
      receiver_name: 'Base',
      metadata: { 'receiver_candidates' => ['Base'] }
    )
    graph = graph_with(
      nodes: [caller, base, child, unused],
      call_sites: [site],
      instantiated_classes: Set['Child', 'Leaf', 'Missing'],
      class_infos: [
        class_info('Base'),
        class_info('Child', superclass: 'Base'),
        class_info('Leaf', superclass: 'Child'),
        class_info('Unused')
      ]
    )

    expect(graph.instantiated_classes).to eq(Set['Child', 'Leaf'])
    expect(graph.resolve_call_site(site).map(&:id)).to eq(['Base#render'])
    expect(graph.resolve_call_site(site, rta: true).map(&:id)).to eq([])
  end

  it 'resolves bounded ambiguous fallbacks conservatively' do
    caller = node('Caller#run', owner: 'Caller', name: 'run')
    first = node('First#render', owner: 'First', name: 'render')
    second = node('Second#render', owner: 'Second', name: 'render')
    site = call_site(caller_id: caller.id, message: 'render', receiver_kind: :unknown)
    nodes = [caller, first, second]

    strict = graph_with(nodes: nodes, call_sites: [site], ambiguity_limit: 1)
    conservative = graph_with(nodes: nodes, call_sites: [site], ambiguity_limit: 2)

    expect(strict.resolve_call_site(site)).to eq([])
    expect(conservative.resolve_call_site(site)).to contain_exactly(first, second)
  end

  it 'exports graph state for reports' do
    graph = graph_with(nodes: [node('Sample#run')])
    graph.add_profile(Necropsy::AnalyzerProfile.new(name: :spec, kind: :static, soundness: :partial,
                                                    description: 'spec'))

    expect(graph.to_h).to include(
      'nodes' => [include('id' => 'Sample#run')],
      'edges' => [],
      'entry_points' => [],
      'profiles' => [include('name' => 'spec')]
    )
  end

  it 'rejects incompatible dynamic observation metadata instead of merging silently' do
    graph = graph_with(nodes: [node('Sample#run')])
    first = analyzer_result(
      observation: {
        'coverage' => {
          'schema_version' => 2, 'source_revision' => 'abc', 'source_revision_status' => 'match',
          'environment' => 'production'
        }
      }
    )
    second = analyzer_result(
      alive_evidences: [
        Necropsy::AliveEvidence.new(node_id: 'Sample#run', evidence: evidence(kind: :alive))
      ],
      observation: {
        'coverage' => {
          'schema_version' => 2, 'source_revision' => 'old', 'source_revision_status' => 'mismatch',
          'environment' => 'production'
        }
      }
    )

    graph.apply_result(first)
    original = graph.to_h
    expect { graph.apply_result(second) }.to raise_error(Necropsy::Error, /source_revision/)
    expect(graph.to_h).to eq(original)
  end

  it 'does not enable absence-based classification when all dynamic node IDs are unknown' do
    graph = graph_with(nodes: [node('Sample#run')])
    result = analyzer_result(
      alive_evidences: [
        Necropsy::AliveEvidence.new(node_id: 'Other#run', evidence: evidence(analyzer: :coverage, kind: :alive))
      ],
      observation: { 'coverage' => { 'days' => 30 } }
    )

    expect { graph.apply_result(result) }.to output(/matched 0 of 1 dynamic node IDs/).to_stderr
    expect(graph).not_to be_dynamic_enabled
    expect(graph).to be_dynamic_observation
  end

  it 'uses observed dynamic edges as positive liveness evidence' do
    caller = node('Sample#caller', name: 'caller')
    callee = node('Sample#callee', name: 'callee')
    graph = graph_with(nodes: [caller, callee])
    result = analyzer_result(
      edge_evidences: [
        Necropsy::EdgeEvidence.new(
          caller_id: caller.id,
          callee_id: callee.id,
          evidence: evidence(analyzer: :coverage, kind: :call_edge)
        )
      ],
      observation: { 'coverage' => { 'environment' => 'production' } }
    )

    graph.apply_result(result)

    expect(graph).to be_dynamic_alive(caller.id)
    expect(graph).to be_dynamic_alive(callee.id)
  end

  it 'keeps every known endpoint alive and diagnoses partial observed edges' do
    full_caller = node('FullCaller#run')
    full_callee = node('FullCallee#run')
    known_caller = node('KnownCaller#run')
    known_callee = node('KnownCallee#run')
    unobserved = node('Unobserved#run')
    graph = graph_with(nodes: [full_caller, full_callee, known_caller, known_callee, unobserved])
    dynamic_evidence = evidence(analyzer: :coverage, kind: :call_edge)
    result = analyzer_result(
      edge_evidences: [
        edge_evidence(full_caller.id, full_callee.id, dynamic_evidence),
        edge_evidence(known_caller.id, 'MissingCallee#run', dynamic_evidence),
        edge_evidence('MissingCaller#run', known_callee.id, dynamic_evidence),
        edge_evidence('MissingBothCaller#run', 'MissingBothCallee#run', dynamic_evidence)
      ],
      observation: { 'coverage' => { 'environment' => 'production' } }
    )

    expect { graph.apply_result(result) }.to output(
      /fully matched 1 of 4 dynamic edges; partially matched 2; unmatched 1/
    ).to_stderr

    findings = Necropsy::Confidence::Scorer.new(
      graph: graph,
      reachability: Necropsy::Reachability::Result.new(runtime_paths: {}, test_paths: {}),
      project: project_for(create_project)
    ).findings
    expect(findings.map { |finding| finding.node.id }).to eq([unobserved.id])
    expect(graph.edges.map { |edge| [edge.caller_id, edge.callee_id] }).to eq([[full_caller.id, full_callee.id]])
    expect(graph.dynamic_evidence_diagnostic).to include(
      'attempted' => include('edges' => 4),
      'matched' => include('edges' => 1),
      'partially_matched' => include('edges' => 2),
      'unmatched' => include('edges' => 1),
      'unmatched_samples' => include(
        'edges' => [
          'KnownCaller#run -> MissingCallee#run (unmatched callee: MissingCallee#run)',
          'MissingBothCaller#run -> MissingBothCallee#run ' \
          '(unmatched caller: MissingBothCaller#run, callee: MissingBothCallee#run)',
          'MissingCaller#run -> KnownCallee#run (unmatched caller: MissingCaller#run)'
        ]
      )
    )
  end

  it 'indexes incoming edges without mutating empty graph buckets during reads' do
    caller = node('Sample#caller', name: 'caller')
    callee = node('Sample#callee', name: 'callee')
    graph = graph_with(nodes: [caller, callee])
    graph.add_edge(caller.id, callee.id, evidence)

    expect(graph.incoming_edges(callee.id).map(&:caller_id)).to eq([caller.id])
    expect(graph.edges_from('Missing#node')).to eq({})
    expect(graph.uncertainties('Missing#node')).to eq([])
    expect(graph.edges.length).to eq(1)
  end

  it 'invalidates method and dispatch indexes when a node is added' do
    graph = graph_with(nodes: [], class_infos: [class_info('Sample')])

    expect(graph.candidate_nodes('run')).to eq([])
    expect(graph.send(:dispatched_instance_owner, 'Sample', 'run')).to be_nil

    added = node('Sample#run', owner: 'Sample', name: 'run')
    graph.add_node(added)

    expect(graph.candidate_nodes('run')).to eq([added])
    expect(graph.send(:dispatched_instance_owner, 'Sample', 'run')).to eq('Sample')
  end

  it 'does not let test helpers consume the runtime ambiguity budget' do
    runtime = node('Runtime#render', owner: 'Runtime', name: 'render')
    tests = 5.times.map do |index|
      node("SpecHelper#{index}#render", owner: "SpecHelper#{index}", name: 'render', test: true)
    end
    graph = graph_with(nodes: [runtime, *tests], ambiguity_limit: 1)

    expect(graph.candidate_nodes('render')).to contain_exactly(runtime, *tests)
    expect(graph.ambiguous_fallback_candidates('render', domain: :runtime)).to eq([runtime])
    expect(graph.ambiguity_exceeded?('render', domain: :runtime)).to be(false)
  end

  it 'resolves super calls to the nearest ancestor implementation' do
    parent = node('Parent#render', owner: 'Parent', name: 'render')
    child = node('Child#render', owner: 'Child', name: 'render')
    site = call_site(caller_id: child.id, message: 'render', receiver_kind: :super, receiver_name: 'Child')
    graph = graph_with(
      nodes: [parent, child],
      call_sites: [site],
      class_infos: [class_info('Parent'), class_info('Child', superclass: 'Parent')]
    )

    expect(graph.resolve_call_site(site).map(&:id)).to eq(['Parent#render'])
    expect(graph.resolve_call_site(site, rta: true).map(&:id)).to eq(['Parent#render'])
  end

  it 'supports legacy reconciliation of broader standard static edges for the same call site' do
    caller = node('Caller#run', owner: 'Caller', name: 'run')
    base = node('Base#render', owner: 'Base', name: 'render')
    live = node('Live#render', owner: 'Live', name: 'render')
    dead = node('Dead#render', owner: 'Dead', name: 'render')
    site = call_site(
      caller_id: caller.id,
      message: 'render',
      receiver_kind: :instance,
      receiver_name: 'Base',
      metadata: { 'receiver_candidates' => ['Base'] }
    )
    graph = graph_with(
      nodes: [caller, base, live, dead],
      call_sites: [site],
      instantiated_classes: Set['Live'],
      class_infos: [
        class_info('Base', prepends: ['ExternalPrefix']),
        class_info('Live', superclass: 'Base'),
        class_info('Dead', superclass: 'Base')
      ]
    )
    [Necropsy::Analyzers::Static::NameResolution.new, Necropsy::Analyzers::Static::CHA.new].each do |analyzer|
      graph.apply_result(analyzer.analyze(graph, nil))
    end
    result = Necropsy::Analyzers::Static::RTA.new.analyze(graph, nil)
    graph.apply_result(result)
    graph.reconcile_rta_result(result)

    expect(graph.edges.map(&:callee_id)).to eq(['Live#render'])
    expect(graph.incoming_edges(live.id).flat_map(&:evidences).map(&:analyzer)).to contain_exactly(:cha, :rta)
  end

  it 'removes only pruned static evidence identities during legacy RTA reconciliation' do
    caller = node('Caller#run', owner: 'Caller', name: 'run')
    live = node('Live#render', owner: 'Live', name: 'render')
    dead = node('Dead#render', owner: 'Dead', name: 'render')
    site = call_site(caller_id: caller.id, message: 'render', receiver_kind: :unknown)
    graph = graph_with(nodes: [caller, live, dead], call_sites: [site])
    graph.add_edge(caller.id, dead.id, evidence(analyzer: :name_resolution, metadata: site.to_h))
    graph.add_edge(caller.id, dead.id, evidence(analyzer: :cha, metadata: site.to_h))
    graph.add_edge(caller.id, dead.id, evidence(analyzer: :trace_point, metadata: site.to_h))
    result = analyzer_result(
      edge_evidences: [
        Necropsy::EdgeEvidence.new(
          caller_id: caller.id,
          callee_id: live.id,
          evidence: evidence(analyzer: :rta, metadata: site.to_h)
        )
      ],
      observation: { 'rta' => { 'analyzed_sites' => [site.to_h] } }
    )

    graph.apply_result(result)
    graph.reconcile_rta_result(result)

    dead_evidences = graph.incoming_edges(dead.id).flat_map(&:evidences)
    expect(dead_evidences.map(&:analyzer)).to eq([:trace_point])
    expect(graph.edges.map(&:callee_id)).to contain_exactly(dead.id, live.id)
  end

  it 'keys call sites by stable identity before the legacy field fallback' do
    graph = graph_with(nodes: [])
    first = call_site(caller_id: 'Caller#run', message: 'render')
    second = first.with(call_site_id: 'call:v1:second')
    first_payload = first.to_h
    second_payload = second.to_h

    expect(graph.send(:call_site_key, first_payload)).not_to eq(graph.send(:call_site_key, second_payload))
    expect(graph.send(:call_site_key, first_payload.except('call_site_id'))).to eq(
      graph.send(:call_site_key, second_payload.except('call_site_id'))
    )

    physical_first = first_payload.except('call_site_id', 'caller_id').merge(
      'caller_definition_id' => 'def:v1:first'
    )
    physical_second = physical_first.merge('caller_definition_id' => 'def:v1:second')
    expect(graph.send(:call_site_key, physical_first)).not_to eq(graph.send(:call_site_key, physical_second))
  end

  it 'matches unknown dispatch blockers through the message index' do
    target = node('Target#call', owner: 'Target', name: 'call')
    graph = graph_with(nodes: [target])
    unrelated = 100.times.map do |index|
      unresolved_blocker(message: "other_#{index}")
    end
    matching = unresolved_blocker(message: 'call')
    graph.apply_result(analyzer_result(blockers: [*unrelated, matching]))
    allow(graph).to receive(:blocker_matches_node?).and_call_original

    expect(graph.matching_blockers(target)).to eq([matching])
    expect(graph).to have_received(:blocker_matches_node?).once
  end

  it 'does not scan graph nodes while indexing message-bearing owner blockers' do
    target = node('Target#call', owner: 'Target', name: 'call')
    graph = graph_with(nodes: [target], class_infos: [class_info('Target')])
    allow(graph).to receive(:method_nodes).and_call_original
    blockers = 100.times.map do |index|
      unresolved_blocker(
        message: "other_#{index}",
        scope_kind: :owner,
        scope_value: ["Owner#{index}"],
        receiver_kind: :instance
      )
    end
    matching = unresolved_blocker(
      message: 'call', scope_kind: :owner, scope_value: ['Target'], receiver_kind: :instance
    )

    [*blockers, matching].each { |blocker| graph.add_blocker(blocker) }
    allow(graph).to receive(:blocker_matches_node?).and_call_original

    expect(graph).not_to have_received(:method_nodes)
    expect(graph.matching_blockers(target)).to eq([matching])
    expect(graph).to have_received(:blocker_matches_node?).once
  end

  it 'does not scan unrelated declaration blockers with the same message' do
    target = node('Parent#call', owner: 'Parent', visibility: :private)
    graph = graph_with(nodes: [target], class_infos: [class_info('Child', superclass: 'Parent')])
    blockers = 100.times.map do |index|
      unresolved_blocker(message: 'call', scope_kind: :owner, scope_value: "Other#{index}", receiver_kind: :instance)
        .with(kind: :declaration_dependency)
    end
    matching = blockers.first.with(scope_value: %w[Child Missing Child])
    [*blockers, matching].each { |blocker| graph.add_blocker(blocker) }
    allow(graph).to receive(:blocker_matches_node?).and_call_original

    expect(graph.matching_blockers(target)).to eq([matching])
    expect(graph).to have_received(:blocker_matches_node?).once
  end

  it 'matches scoped declarations in insertion order across lookup tables and caller domains' do
    parent = node('Parent#call', owner: 'Parent')
    singleton = node('Parent.call', owner: 'Parent', kind: :singleton_method)
    extension = node('Extension#call', owner: 'Extension')
    unrelated = node('Other#call', owner: 'Other')
    graph = graph_with(
      nodes: [parent, singleton, extension, unrelated],
      class_infos: [
        class_info('Child', superclass: 'Parent', extends: ['Extension']),
        class_info('Dynamic', dynamic: true)
      ]
    )
    symbol = scope_blocker(:symbol, parent.symbol_id)
    instance = unresolved_blocker(message: 'call', scope_kind: :owner, scope_value: 'Child', receiver_kind: :instance)
               .with(kind: :declaration_dependency)
    constant = unresolved_blocker(message: 'call', receiver_kind: :constant).with(
      kind: :remove_method, metadata: { 'receiver_kind' => 'constant', 'owner_scope' => %w[Missing Child] }
    )
    dynamic = constant.with(reason: 'dynamic receiver', metadata: constant.metadata.merge('owner_scope' => ['Dynamic']))
    test_only = instance.with(metadata: instance.metadata.merge('caller_domain' => 'test'))
    [constant, symbol, dynamic, instance, test_only].each { |blocker| graph.add_blocker(blocker) }

    expect(graph.matching_blockers(parent)).to eq([symbol, dynamic, instance])
    expect(graph.matching_blockers(parent, caller_domain: :test)).to eq([test_only])
    expect(graph.matching_blockers(singleton)).to eq([constant, dynamic])
    expect(graph.matching_blockers(extension)).to eq([constant, dynamic])
    expect(graph.matching_blockers(unrelated)).to eq([dynamic])

    graph.send(:remove_blockers_matching, validate_retained: false) { |blocker| blocker == instance }
    expect(graph.matching_blockers(parent)).to eq([symbol, dynamic])
    graph.add_blocker(instance)
    expect(graph.matching_blockers(parent)).to eq([symbol, dynamic, instance])
  end

  it 'refreshes declaration blocker candidates when dispatch is reset' do
    parent = node('Parent#call', owner: 'Parent')
    graph = graph_with(nodes: [parent], class_infos: [class_info('Child')])
    instance = unresolved_blocker(message: 'call', scope_kind: :owner, scope_value: 'Child', receiver_kind: :instance)
               .with(kind: :declaration_dependency)
    other = instance.with(scope_value: 'Other')
    [instance, other].each { |blocker| graph.add_blocker(blocker) }

    expect(graph.matching_blockers(parent)).to be_empty
    graph.class_infos['Child'] = class_info('Child', superclass: 'Parent')
    graph.add_node(node('Child#call', owner: 'Child'))

    expect(graph.matching_blockers(parent)).to eq([instance])
  end

  it 'matches message-less owner blockers against nodes added later without rebuilding indexes' do
    graph = graph_with(nodes: [], class_infos: [class_info('Target')])
    blocker = scope_blocker(:owner, 'Target')
    graph.add_blocker(blocker)
    allow(graph).to receive(:initialize_blocker_indexes).and_call_original

    target = node('Target#call', owner: 'Target', name: 'call')
    graph.add_node(target)

    expect(graph).not_to have_received(:initialize_blocker_indexes)
    expect(graph.matching_blockers(target)).to eq([blocker])
  end

  it 'indexes exact blockers for every supported scope kind' do
    target = node(
      'Billing::Handler#call', owner: 'Billing::Handler', name: 'call', file: 'app/billing/handler.rb'
    )
    other = node('Shipping::Handler#save', owner: 'Shipping::Handler', name: 'save', file: 'app/shipping/handler.rb')
    graph = graph_with(
      nodes: [target, other],
      class_infos: [class_info('Billing::Handler'), class_info('Shipping::Handler')]
    )
    matching = [
      scope_blocker(:definition, target.graph_id),
      scope_blocker(:symbol, target.symbol_id),
      scope_blocker(:message, target.name),
      scope_blocker(:owner, target.owner),
      scope_blocker(:namespace, 'Billing'),
      scope_blocker(:file, target.file),
      scope_blocker(:global, '*')
    ]
    matching.each { |blocker| graph.add_blocker(blocker) }

    expect(graph.matching_blockers(target)).to contain_exactly(*matching)
    expect(graph.matching_blockers(other)).to eq([matching.last])
  end

  it 'uses the glob bucket for every supported scope kind' do
    target = node(
      'Billing::Handler#call', owner: 'Billing::Handler', name: 'call', file: 'app/billing/handler.rb'
    )
    graph = graph_with(nodes: [target], class_infos: [class_info('Billing::Handler')])
    matching = [
      scope_blocker(:definition, 'Billing::*#ca*', scope_match: :glob),
      scope_blocker(:symbol, 'Billing::*#ca*', scope_match: :glob),
      scope_blocker(:message, 'ca*', scope_match: :glob),
      scope_blocker(:owner, 'Billing::*', scope_match: :glob),
      scope_blocker(:namespace, 'Bill*', scope_match: :glob),
      scope_blocker(:file, 'app/**/handler.rb', scope_match: :glob),
      scope_blocker(:global, '*', scope_match: :glob)
    ]
    matching.each { |blocker| graph.add_blocker(blocker) }

    expect(graph.matching_blockers(target)).to contain_exactly(*matching)
  end

  it 'does not scan unrelated exact definition blockers during a match' do
    target = node('Target#call', owner: 'Target', name: 'call')
    graph = graph_with(nodes: [target])
    100.times { |index| graph.add_blocker(scope_blocker(:definition, "Missing#{index}#call")) }
    matching = scope_blocker(:definition, target.graph_id)
    graph.add_blocker(matching)
    allow(graph).to receive(:blocker_matches_node?).and_call_original

    expect(graph.matching_blockers(target)).to eq([matching])
    expect(graph).to have_received(:blocker_matches_node?).once
  end

  it 'checks only exact symbol candidates for same-named methods and preserves domain and visibility' do
    predicate = node(
      'Billing::Override#active?', owner: 'Billing::Override', definition_id: 'def:v1:predicate', visibility: :private
    )
    writer = node('Billing::Writer.[]=', owner: 'Billing::Writer', kind: :singleton_method)
    unrelated = node('Shipping::Override#active?', owner: 'Shipping::Override')
    graph = graph_with(nodes: [predicate, writer, unrelated])
    symbols = [predicate.symbol_id, writer.symbol_id.to_sym]
    matching = unresolved_blocker(message: 'active?', scope_kind: :symbol, scope_value: symbols, receiver_kind: :implicit)
    explicit = matching.with(metadata: matching.metadata.merge('original_message' => 'public_send'))
    test_only = matching.with(metadata: matching.metadata.merge('caller_domain' => 'test'))
    other = scope_blocker(:symbol, 'Elsewhere#active?')
    [matching, explicit, test_only, other].each { |blocker| graph.add_blocker(blocker) }
    allow(graph).to receive(:blocker_matches_node?).and_call_original

    expect(graph.matching_blockers(predicate)).to eq([matching])
    expect(graph.matching_blockers(writer)).to eq([matching, explicit])
    expect(graph.matching_blockers(predicate, caller_domain: :test)).to eq([test_only])
    expect(graph.matching_blockers(unrelated)).to be_empty
    expect(graph).not_to have_received(:blocker_matches_node?).with(other, anything)
    expect(graph).not_to have_received(:blocker_matches_node?).with(matching, unrelated)
  end

  it 'preserves the order of exact symbol and message blockers through removal and reinsertion' do
    target = node('Target#call', owner: 'Target')
    graph = graph_with(nodes: [target])
    definition = scope_blocker(:definition, target.graph_id)
    first = scope_blocker(:symbol, target.symbol_id)
    message = scope_blocker(:message, target.name)
    last = first.with(scope_value: [target.symbol_id, target.symbol_id])
    [definition, first, message, last].each { |blocker| graph.add_blocker(blocker) }

    expect(graph.matching_blockers(target)).to eq([first, message, last, definition])

    graph.send(:remove_blockers_matching, validate_retained: false) { |blocker| blocker == first }
    expect(graph.matching_blockers(target)).to eq([message, last, definition])
    graph.send(:remove_blockers_matching) { |blocker| blocker == message }
    graph.add_blocker(first)

    expect(graph.matching_blockers(target)).to eq([last, first, definition])
  end

  it 'deduplicates the same producer and call site with a constant-time key index' do
    target = node('Target#call', owner: 'Target', name: 'call')
    graph = graph_with(nodes: [target])
    first = unresolved_blocker(message: 'call')
    duplicate = first.with(metadata: first.metadata.merge('candidate_count' => 100))
    other_site = first.with(metadata: first.metadata.merge('line' => 9))

    [first, duplicate, other_site].each { |blocker| graph.add_blocker(blocker) }

    expect(graph.blockers).to eq([first, other_site])
    expect(graph.matching_blockers(target)).to eq([first, other_site])
  end

  it 'matches instance, constant, implicit, and unknown receiver scopes without crossing unrelated owners' do
    parent_instance = node('BaseParent#call', owner: 'BaseParent', name: 'call')
    child_instance = node('BaseChild#call', owner: 'BaseChild', name: 'call')
    private_child = node('PrivateChild#call', owner: 'PrivateChild', name: 'call', visibility: :private)
    parent_singleton = node('BaseParent.call', kind: :singleton_method, owner: 'BaseParent', name: 'call')
    unrelated = node('Other::Target#call', owner: 'Other::Target', name: 'call')
    graph = graph_with(
      nodes: [parent_instance, child_instance, private_child, parent_singleton, unrelated],
      class_infos: [
        class_info('BaseParent'),
        class_info('Base', superclass: 'BaseParent'),
        class_info('BaseChild', superclass: 'Base'),
        class_info('PrivateChild', superclass: 'Base'),
        class_info('Other::Target')
      ]
    )
    instance = unresolved_blocker(message: 'call', scope_kind: :owner, scope_value: ['Base'],
                                  receiver_kind: :instance)
    constant = unresolved_blocker(message: 'call', scope_kind: :owner, scope_value: ['Base'],
                                  receiver_kind: :constant)
    implicit = unresolved_blocker(message: 'call', scope_kind: :owner, scope_value: ['Base'],
                                  receiver_kind: :implicit)
    unknown = unresolved_blocker(message: 'call')

    graph.add_blocker(instance)
    expect(graph.matching_blockers(parent_instance)).to eq([instance])
    expect(graph.matching_blockers(child_instance)).to eq([instance])
    expect(graph.matching_blockers(private_child)).to eq([])
    expect(graph.matching_blockers(unrelated)).to eq([])

    graph = graph_with(nodes: graph.nodes.values, class_infos: graph.class_infos.values)
    graph.add_blocker(constant)
    expect(graph.matching_blockers(parent_singleton)).to eq([constant])
    expect(graph.matching_blockers(parent_instance)).to eq([])

    graph.add_blocker(implicit)
    expect(graph.matching_blockers(private_child)).to eq([implicit])
    expect(graph.matching_blockers(unrelated)).to eq([])

    graph.add_blocker(unknown)
    expect(graph.matching_blockers(parent_instance)).to include(unknown)
    expect(graph.matching_blockers(parent_singleton)).to include(unknown)
    expect(graph.matching_blockers(private_child)).not_to include(unknown)
  end

  it 'supports namespace scope and public-send visibility' do
    public_target = node('Billing::Handler#call', owner: 'Billing::Handler', name: 'call')
    protected_target = node('Billing::Fallback#call', owner: 'Billing::Fallback', name: 'call', visibility: :protected)
    private_target = node('Billing::Private#call', owner: 'Billing::Private', name: 'call', visibility: :private)
    other_target = node('Shipping::Handler#call', owner: 'Shipping::Handler', name: 'call')
    graph = graph_with(nodes: [public_target, protected_target, private_target, other_target])
    blocker = unresolved_blocker(
      message: 'call', scope_kind: :namespace, scope_value: 'Billing', receiver_kind: :unknown,
      original_message: 'public_send'
    )
    graph.add_blocker(blocker)

    expect(graph.matching_blockers(public_target)).to eq([blocker])
    expect(graph.matching_blockers(protected_target)).to eq([])
    expect(graph.matching_blockers(private_target)).to eq([])
    expect(graph.matching_blockers(other_target)).to eq([])
  end

  it 'matches private targets only for reflective APIs that can access them' do
    private_target = node('Target#call', owner: 'Target', name: 'call', visibility: :private)
    policies = {
      'send' => true,
      '__send__' => true,
      'method' => true,
      'public_send' => false,
      'respond_to?' => false,
      'regular_call' => false
    }

    policies.each do |original_message, expected|
      graph = graph_with(nodes: [private_target])
      graph.add_blocker(unresolved_blocker(message: 'call', original_message: original_message))

      expect(graph.matching_blockers(private_target).any?).to eq(expected), original_message
    end

    graph = graph_with(nodes: [private_target])
    graph.add_blocker(
      unresolved_blocker(message: 'call', original_message: 'respond_to?', include_private: true)
    )
    expect(graph.matching_blockers(private_target).any?).to eq(true)
  end

  it 'does not apply test-only unresolved dispatch to production definitions' do
    target = node('Target#call', owner: 'Target', name: 'call')
    graph = graph_with(nodes: [target])
    test_blocker = unresolved_blocker(message: 'call', domain: :test)
    runtime_blocker = unresolved_blocker(message: 'call', domain: :runtime)
    graph.apply_result(analyzer_result(blockers: [test_blocker, runtime_blocker]))

    expect(graph.matching_blockers(target)).to eq([runtime_blocker])
    expect(graph.matching_blockers(target, caller_domain: :test)).to eq([test_blocker])
  end

  it 'does not lose blocked definitions when an unknown scope broadens' do
    billing = node('Billing::Handler#call', owner: 'Billing::Handler', name: 'call')
    shipping = node('Shipping::Handler#call', owner: 'Shipping::Handler', name: 'call')
    nodes = [billing, shipping]
    scoped_graph = graph_with(nodes: nodes)
    scoped_graph.add_blocker(
      unresolved_blocker(message: 'call', scope_kind: :namespace, scope_value: 'Billing')
    )
    unknown_graph = graph_with(nodes: nodes)
    unknown_graph.add_blocker(unresolved_blocker(message: 'call'))

    scoped_matches = nodes.select { |candidate| scoped_graph.matching_blockers(candidate).any? }.to_set(&:id)
    unknown_matches = nodes.select { |candidate| unknown_graph.matching_blockers(candidate).any? }.to_set(&:id)

    expect(scoped_matches).to be_subset(unknown_matches)
  end

  it 'quarantines uncanonicalizable blocker keys without leaving either target unblocked' do
    first_target = node('First#call', owner: 'First', name: 'call', visibility: :private)
    second_target = node('Second#call', owner: 'Second', name: 'call', visibility: :private)
    graph = graph_with(nodes: [first_target, second_target])
    first_known = [first_target.graph_id]
    first_known << first_known
    second_known = [second_target.graph_id]
    second_known << second_known
    blockers = [first_known, second_known].map do |known_targets|
      unresolved_blocker(message: 'call').then do |blocker|
        blocker.with(metadata: blocker.metadata.merge('known_target_definition_ids' => known_targets))
      end
    end

    blockers.each { |blocker| graph.add_blocker(blocker) }

    expect(graph.blockers.map(&:kind)).to eq([:blocker_invalid])
    expect(graph.matching_blockers(first_target).map(&:kind)).to eq([:blocker_invalid])
    expect(graph.matching_blockers(second_target).map(&:kind)).to eq([:blocker_invalid])
    expect { JSON.generate(graph.to_h) }.not_to raise_error
  end

  it 'removes blocker batches without deleting each element from the backing array' do
    graph = graph_with(nodes: [])
    20.times do |index|
      graph.add_blocker(unresolved_blocker(message: "message_#{index}"))
    end
    guarded_array = Class.new(Array) do
      def delete(*)
        raise 'per-element deletion is quadratic'
      end
    end.new(graph.blockers)
    graph.instance_variable_set(:@blockers, guarded_array)

    expect do
      graph.send(:remove_blockers_matching) { |blocker| blocker.source == :name_resolution }
    end.not_to raise_error
    expect(graph.blockers).to eq([])
  end

  it 'quarantines blockers that become cyclic before an index rebuild' do
    private_target = node('Private#call', owner: 'Private', name: 'call', visibility: :private)
    graph = graph_with(nodes: [private_target])
    assumptions = ['initial']
    retained = unresolved_blocker(message: 'call').then do |blocker|
      blocker.with(metadata: blocker.metadata.merge('assumptions' => assumptions))
    end
    removable = unresolved_blocker(message: 'other')
    graph.add_blocker(retained)
    graph.add_blocker(removable)
    assumptions << assumptions

    expect do
      graph.send(:remove_blockers_matching) { |blocker| blocker.message == 'other' }
    end.not_to raise_error
    expect(graph.blockers.map(&:kind)).to eq([:blocker_invalid])
    expect(graph.matching_blockers(private_target).map(&:kind)).to eq([:blocker_invalid])
  end

  it 'skips targets already visited without losing a nil-valued root or changing later reads' do
    a, b, c = %w[A#run B#run C#run].map { |id| node(id) }
    graph = graph_with(nodes: [a, b, c])
    graph.add_edge(a.id, a.id, evidence)
    graph.add_edge(a.id, b.id, evidence)
    graph.add_edge(a.id, c.id, evidence)
    paths = { a.id => nil, b.id => a.id }.freeze

    expect(graph.edges_from(a.id, excluding: paths).keys).to eq([c.id])
    expect(graph.edges_from(a.id).keys).to eq([a.id, b.id, c.id])
    expect { graph.edges_from(a.id, projection: :invalid, excluding: paths) }.to raise_error(ArgumentError)
  end
end

def edge_evidence(caller_id, callee_id, evidence)
  Necropsy::EdgeEvidence.new(caller_id: caller_id, callee_id: callee_id, evidence: evidence)
end
