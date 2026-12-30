# frozen_string_literal: true

RSpec.describe Necropsy::Reporter do
  describe '#render' do
    subject(:rendered) { described_class.new(report).render(format: format, min_confidence: min_confidence) }

    let(:min_confidence) { :low }

    context 'with human output' do
      let(:format) { :human }
      let(:min_confidence) { :high }
      let(:report) do
        report_with_findings([
                               finding(id: 'Sample#dead', confidence: :high, file: 'app/sample.rb', line: 3),
                               finding(id: 'Sample#maybe', confidence: :low, file: 'app/sample.rb', line: 8)
                             ])
      end

      it 'renders only findings at or above the requested confidence' do
        expect(rendered).to include('Necropsy report', 'Findings: 1', '[high] Sample#dead [Sample#dead] app/sample.rb:3')
        expect(rendered).not_to include('Sample#maybe')
      end
    end

    context 'with analysis-scope diagnostics' do
      let(:format) { :human }
      let(:graph) do
        result = scan_result(
          nodes: [],
          scope_diagnostics: {
            'analyze_file_count' => 1,
            'reference_file_count' => 3,
            'reference_only_ruby_files' => ['exe/tool'],
            'potential_callers_outside_reference' => {
              'count' => 2,
              'runtime_count' => 1,
              'samples' => ['app/caller.rb', 'spec/caller_spec.rb']
            },
            'potential_entry_points_outside_analyze' => [
              { 'file' => 'exe/tool', 'reference_status' => 'reference_only' }
            ],
            'ignored_symlinks' => ['linked/outside.rb']
          }
        )
        Necropsy::CallGraph.new(result)
      end
      let(:report) { report_with_findings([], graph: graph) }

      it 'makes narrowed analysis and safely ignored paths visible' do
        expect(rendered).to include(
          'Analysis scope: analyzed Ruby=1, reference files=3, reference-only Ruby=1',
          'Potential callers outside reference: 2 (runtime=1): app/caller.rb, spec/caller_spec.rb',
          'Potential entry point outside analysis: exe/tool [reference_only]',
          'Ignored symlink: linked/outside.rb'
        )
      end
    end

    context 'with partially matched dynamic evidence' do
      let(:format) { :human }
      let(:report) do
        full_caller = node('FullCaller#run')
        full_callee = node('FullCallee#run')
        partial_caller = node('PartialCaller#run')
        graph = graph_with(nodes: [node('Sample#live'), full_caller, full_callee, partial_caller])
        dynamic_edge = evidence(analyzer: :coverage, kind: :call_edge)
        result = analyzer_result(
          edge_evidences: [
            Necropsy::EdgeEvidence.new(
              caller_id: full_caller.id, callee_id: full_callee.id, evidence: dynamic_edge
            ),
            Necropsy::EdgeEvidence.new(
              caller_id: partial_caller.id, callee_id: 'MissingCallee#run', evidence: dynamic_edge
            ),
            Necropsy::EdgeEvidence.new(
              caller_id: 'MissingCaller#run', callee_id: 'OtherMissingCallee#run', evidence: dynamic_edge
            )
          ],
          alive_evidences: [
            Necropsy::AliveEvidence.new(node_id: 'Sample#live', evidence: evidence(kind: :alive)),
            Necropsy::AliveEvidence.new(node_id: 'Other#live', evidence: evidence(kind: :alive))
          ],
          observation: { 'coverage' => { 'environment' => 'production' } }
        )
        graph.apply_result(result)
        report_with_findings([], graph: graph)
      end

      it 'renders match counts and an unmatched sample' do
        output = nil

        expect { output = rendered }.to output(
          /matched 1 of 2 dynamic node IDs.*fully matched 1 of 3 dynamic edges; partially matched 1; unmatched 1/m
        ).to_stderr
        expect(output).to include(
          'Dynamic evidence (positive-only): nodes attempted=2 matched=1 partial=0 unmatched=1; ' \
          'edges attempted=3 matched=1 partial=1 unmatched=1',
          'Unmatched dynamic evidence: Other#live, '
        )
        diagnostic = report.to_h.fetch('diagnostics').fetch('dynamic_evidence')
        expect(diagnostic).to include(
          'attempted' => { 'nodes' => 2, 'edges' => 3 },
          'matched' => { 'nodes' => 1, 'edges' => 1 },
          'partially_matched' => { 'nodes' => 0, 'edges' => 1 },
          'unmatched' => { 'nodes' => 1, 'edges' => 1 }
        )
        %w[nodes edges].each do |kind|
          expect(diagnostic.dig('attempted', kind)).to eq(
            diagnostic.dig('matched', kind) + diagnostic.dig('partially_matched', kind) +
            diagnostic.dig('unmatched', kind)
          )
        end
      end
    end

    context 'with a blocked finding' do
      let(:format) { :human }
      let(:min_confidence) { :high }
      let(:blocker) do
        Necropsy::Blocker.new(
          kind: :unknown_dispatch,
          scope_kind: :message,
          scope_value: 'call',
          source: :name_resolution,
          reason: 'receiver is unknown',
          suggested_action: :review_receiver_flow,
          metadata: {
            'caller_id' => 'Router#route', 'caller_domain' => 'runtime', 'message' => 'call',
            'file' => 'app/router.rb', 'line' => 12
          }
        )
      end
      let(:report) do
        report_with_findings([
                               finding(id: 'Handler#call', classification: :blocked, confidence: :low,
                                       file: 'app/handler.rb', line: 4, blockers: [blocker])
                             ])
      end

      it 'keeps blocker diagnostics visible independently of candidate confidence filtering' do
        expect(rendered).to include(
          'blocked (1)',
          '[low] Handler#call [Handler#call] app/handler.rb:4',
          'blocker unknown_dispatch at app/router.rb:12 caller=Router#route',
          'scope message="call" message=call',
          'reason receiver is unknown'
        )
      end

      it 'serializes blockers in JSON findings' do
        payload = JSON.parse(described_class.new(report).render(format: :json))

        expect(payload.dig('findings', 0, 'blockers', 0)).to include(
          'kind' => 'unknown_dispatch', 'scope_kind' => 'message', 'reason' => 'receiver is unknown'
        )
      end
    end

    context 'without an explicit confidence threshold' do
      let(:report) do
        report_with_findings([
                               finding(id: 'Sample#dead', confidence: :medium),
                               finding(id: 'Sample#maybe', confidence: :low)
                             ])
      end

      it 'omits low-confidence findings by default' do
        output = described_class.new(report).render

        expect(output).to include('Findings: 1', 'Sample#dead')
        expect(output).not_to include('Sample#maybe')
      end
    end

    context 'with GitHub annotations' do
      let(:format) { :github }
      let(:report) do
        logical = finding(
          id: 'Sample#dead', confidence: :high, classification: :unreachable, file: 'app/sample.rb', line: 3
        )
        physical = logical.with(node: logical.node.with(definition_id: 'def:v1:dead'))
        report_with_findings([physical])
      end

      it 'renders workflow warning commands' do
        expect(rendered).to eq(
          '::warning file=app/sample.rb,line=3,title=Necropsy high::unreachable Sample#dead ' \
          'definition_id=def:v1:dead confidence=high'
        )
      end
    end

    context 'with invalid analysis health in machine reporters' do
      let(:health) do
        Necropsy::AnalysisHealth.from_reasons([
                                                {
                                                  severity: :invalid,
                                                  code: 'analyzer_failure',
                                                  message: 'fixture analyzer failed',
                                                  file: 'lib/analyzer.rb',
                                                  line: 7
                                                }
                                              ])
      end
      let(:report) { report_with_findings([], health: health) }

      it 'emits an error annotation with the health reason' do
        expect(described_class.new(report).render(format: :github)).to eq(
          '::error file=lib/analyzer.rb,line=7,title=Necropsy analysis invalid::' \
          'analyzer_failure: fixture analyzer failed'
        )
      end

      it 'embeds structured health in SARIF run properties' do
        payload = JSON.parse(described_class.new(report).render(format: :sarif))

        expect(payload.dig('runs', 0, 'properties', 'analysisHealth')).to eq(health.to_h)
      end
    end

    context 'with streaming graph output' do
      let(:format) { :ndjson }
      let(:report) { report_with_findings([finding(id: 'Sample#dead')]) }

      it 'can stop at the first node without constructing any edges or relations' do
        report.graph.add_edge('Sample#dead', 'Sample#dead', evidence)
        expect(Necropsy::Edge).not_to receive(:new)
        expect(Necropsy::EdgeRelation).not_to receive(:new)
        records = described_class.new(report).each_ndjson.take(2)
        expect(records.map { |line| JSON.parse(line)['record'] }).to eq(%w[report node])
      end

      it 'emits edges and relations in graph export order without materializing either collection' do
        graph = graph_with(nodes: %w[C#run A#call B#test].map { |id| node(id) })
        graph.add_edge('C#run', 'A#call', evidence)
        graph.add_edge('A#call', 'B#test', evidence)
        graph.add_edge('A#call', 'B#test', evidence(details: 'other path'))
        expected = graph.to_h
        expect(graph).not_to receive(:edges)
        expect(graph).not_to receive(:edge_relations)
        records = described_class.new(report_with_findings([], graph: graph)).each_ndjson.map { |line| JSON.parse(line) }
        expect(records.select { |item| item['record'] == 'edge' }.map { |item| item['data'] }).to eq(expected.fetch('edges'))
        expect(records.select { |item| item['record'] == 'edge_relation' }.map { |item| item['data'] }).to eq(expected.fetch('edge_relations'))
      end

      it 'exports full collision and resolution diagnostics after new evidence arrives' do
        site = call_site(caller_id: 'C#run', message: 'call', call_site_id: 'site')
        graph = graph_with(nodes: [node('C#run'), node('C#call')], call_sites: [site])
        graph.add_edge('C#run', 'C#call', evidence)
        output = described_class.new(report_with_findings([], graph: graph))
        first = Necropsy::Resolution.new(call_site_id: 'site', target_definition_ids: [], status: :complete)
        graph.apply_result(analyzer_result(resolutions: [Necropsy::ResolutionRecord.new(resolution: first, producer: 'a')]))
        expect(graph.resolution_conflicts).to be_empty

        second = first.with(target_definition_ids: ['C#call'])
        graph.apply_result(analyzer_result(resolutions: [Necropsy::ResolutionRecord.new(resolution: second, producer: 'b')]))
        6.times do |index|
          %w[first second].each do |details|
            graph.add_edge('C#run', 'C#call', evidence(details: details).with(evidence_id: "id#{index}"))
          end
        end
        metadata = JSON.parse(output.each_ndjson.to_a.last).fetch('data')
        expect(metadata.fetch('resolution_conflicts')).to eq(graph.resolution_conflicts).and have_attributes(size: 1)
        expect(metadata.fetch('evidence_collisions')).to eq(graph.evidence_collisions).and have_attributes(size: 6)
      end

      it 'emits independently parseable records without nesting the graph in the report' do
        records = described_class.new(report).each_ndjson.map { |line| JSON.parse(line) }

        expect(records).to include(
          include('schema' => 'necropsy.graph.ndjson.v1', 'record' => 'report'),
          include('schema' => 'necropsy.graph.ndjson.v1', 'record' => 'node'),
          include('schema' => 'necropsy.graph.ndjson.v1', 'record' => 'graph_metadata')
        )
        expect(records.find { |record| record['record'] == 'report' }.fetch('data')).not_to include('graph')
        expect(rendered.lines).to all(satisfy { |line| JSON.parse(line) })
      end
    end

    context 'with only an incomplete source diagnostic' do
      let(:source_error) do
        Necropsy::SourceError.new(
          file: 'lib/broken.rb', line: 4, message: 'unexpected end-of-input', type: :unexpected_token
        )
      end
      let(:root_node) do
        node('file:lib/broken.rb', kind: :block_entry, file: 'lib/broken.rb', owner: nil, name: 'lib/broken.rb')
      end
      let(:graph) do
        result = scan_result(nodes: [root_node]).with(
          file_statuses: { 'lib/broken.rb' => :recovered }, source_errors: [source_error]
        )
        Necropsy::CallGraph.new(result)
      end
      let(:report) { report_with_findings([], graph: graph) }

      it 'emits a GitHub annotation independently of the finding threshold' do
        output = described_class.new(report).render(format: :github, min_confidence: :certain)

        expect(report.findings).to eq([])
        expect(output).to include(
          'file=lib/broken.rb,line=4,title=Necropsy incomplete source',
          'Incomplete source (recovered, unexpected_token): unexpected end-of-input'
        )
      end

      it 'emits a SARIF result and rule without a dead-code finding' do
        payload = JSON.parse(described_class.new(report).render(format: :sarif, min_confidence: :certain))
        run = payload.fetch('runs').first

        expect(run.dig('tool', 'driver', 'rules')).to include(include('id' => 'parse_incomplete'))
        expect(run.fetch('results')).to contain_exactly(
          include(
            'ruleId' => 'parse_incomplete',
            'level' => 'warning',
            'locations' => [include('physicalLocation' => include(
              'artifactLocation' => { 'uri' => 'lib/broken.rb' },
              'region' => { 'startLine' => 4 }
            ))]
          )
        )
      end
    end

    context 'with SARIF output' do
      let(:format) { :sarif }
      let(:report) do
        dead = finding(
          id: 'Sample#dead', confidence: :certain, classification: :unreachable, file: 'app/sample.rb', line: 3
        )
        dead = dead.with(node: dead.node.with(definition_id: 'def:v1:dead'))
        report_with_findings([
                               dead,
                               finding(id: 'Sample#maybe', confidence: :low, classification: :unused,
                                       file: 'app/sample.rb', line: 8)
                             ])
      end
      let(:payload) { JSON.parse(rendered) }
      let(:results) { payload.fetch('runs').first.fetch('results') }

      it 'maps findings into SARIF results and levels' do
        expect(payload).to include('version' => '2.1.0')
        expect(results.map { |result| result.fetch('level') }).to contain_exactly('error', 'note')
        expect(results.first.fetch('partialFingerprints')).to include('necropsy')
        dead_result = results.find { |result| result.dig('properties', 'definitionId') == 'def:v1:dead' }
        expect(dead_result.fetch('properties')).to include(
          'symbolId' => 'Sample#dead',
          'definitionId' => 'def:v1:dead',
          'logicalFingerprint' => report.findings.first.logical_fingerprint,
          'physicalFingerprint' => report.findings.first.physical_fingerprint
        )
        expect(dead_result.dig('partialFingerprints', 'necropsy')).to eq(report.findings.first.fingerprint)
        expect(dead_result.dig('partialFingerprints', 'necropsyPhysicalDefinition')).to eq(
          report.findings.first.physical_fingerprint
        )
        expect(payload.dig('runs', 0, 'properties', 'necropsyFingerprintCompatibility')).to include(
          'fingerprint' => match(/legacy logical/)
        )
      end
    end

    context 'with SARIF witness and blocker locations' do
      let(:format) { :sarif }
      let(:root_node) do
        node(
          'file:spec/sample_spec.rb',
          kind: :block_entry, owner: nil, name: 'spec/sample_spec.rb', file: 'spec/sample_spec.rb', line: 1, test: true
        )
      end
      let(:test_only) do
        finding(id: 'Sample#test_only', classification: :test_only_reachable, confidence: :medium,
                file: 'app/sample.rb', line: 4)
      end
      let(:blocker) do
        Necropsy::Blocker.new(
          kind: :unparsed_external_reference,
          scope_kind: :definition,
          scope_value: 'Sample#blocked',
          source: :non_ruby_reference_scan,
          reason: 'referenced by a route manifest',
          metadata: { 'file' => 'config/routes.yml', 'line' => 7 }
        )
      end
      let(:blocked) do
        finding(id: 'Sample#blocked', classification: :blocked, confidence: :low,
                file: 'app/sample.rb', line: 8, blockers: [blocker])
      end
      let(:report) do
        graph = graph_with(nodes: [root_node, test_only.node, blocked.node])
        reachability = Necropsy::Reachability::Result.new(
          runtime_paths: {},
          test_paths: { root_node.graph_id => nil, test_only.node.graph_id => root_node.graph_id }
        )
        Necropsy::Report.new(root: '/repo', graph: graph, findings: [test_only, blocked], reachability: reachability)
      end
      let(:results) { JSON.parse(rendered).dig('runs', 0, 'results') }

      it 'emits only real reachability witnesses as code flows' do
        test_result = results.find { |result| result.dig('properties', 'symbolId') == 'Sample#test_only' }
        blocked_result = results.find { |result| result.dig('properties', 'symbolId') == 'Sample#blocked' }
        locations = test_result.dig('codeFlows', 0, 'threadFlows', 0, 'locations')

        expect(locations.map { |location| location.dig('location', 'physicalLocation', 'artifactLocation', 'uri') })
          .to eq(['spec/sample_spec.rb', 'app/sample.rb'])
        expect(test_result.dig('codeFlows', 0, 'properties')).to eq('domain' => 'test')
        expect(blocked_result).not_to have_key('codeFlows')
      end

      it 'emits blocker call sites and external references as related locations' do
        blocked_result = results.find { |result| result.dig('properties', 'symbolId') == 'Sample#blocked' }

        expect(blocked_result.fetch('relatedLocations')).to contain_exactly(
          include(
            'physicalLocation' => {
              'artifactLocation' => { 'uri' => 'config/routes.yml' },
              'region' => { 'startLine' => 7 }
            },
            'properties' => include('blockerKind' => 'unparsed_external_reference')
          )
        )
      end
    end

    it 'renders an actionable baseline migration review' do
      output = described_class.render_baseline_review(
        'baseline_path' => '/repo/.necropsy_baseline.yml',
        'baseline_schema_version' => 1,
        'ambiguities' => [{
          'strategy' => 'logical_fingerprint',
          'reason' => 'multiple_current_definitions',
          'baseline' => { 'node_id' => 'Repeated#run' },
          'candidates' => [
            {
              'symbol_id' => 'Repeated#run', 'definition_id' => 'def:v1:first',
              'file' => 'lib/repeated.rb', 'line' => 3
            },
            {
              'symbol_id' => 'Repeated#run', 'definition_id' => 'def:v1:second',
              'file' => 'lib/repeated.rb', 'line' => 8
            }
          ]
        }]
      )

      expect(output).to include('Baseline migration requires review', 'Repeated#run via logical_fingerprint')
      expect(output).to include('def:v1:first', 'def:v1:second', 'Regenerate the baseline')
    end

    context 'with definition-resolution ambiguity' do
      let(:format) { :human }
      let(:report) do
        graph = graph_with(nodes: [])
        graph.observation['definition_resolution'] = {
          'ambiguous_input_count' => 6,
          'ambiguous_inputs' => 6.times.map do |index|
            {
              'kind' => 'alive', 'identifier' => "Repeated#{index}#run",
              'definition_ids' => ["def:v1:#{index}-a", "def:v1:#{index}-b"]
            }
          end
        }
        report_with_findings([], graph: graph)
      end

      it 'renders a bounded summary of ambiguous inputs' do
        expect(rendered).to include(
          'Ambiguous definition inputs: 6',
          'alive Repeated0#run -> def:v1:0-a, def:v1:0-b',
          '... 1 more'
        )
        expect(rendered).not_to include('Repeated5#run')
      end
    end

    context 'with a graph-recorded definition-resolution ambiguity' do
      let(:format) { :human }
      let(:report) do
        first = node('Repeated#run', definition_id: 'def:v1:first')
        second = node('Repeated#run', definition_id: 'def:v1:second')
        graph = graph_with(nodes: [first, second])
        graph.add_alive('Repeated#run', evidence(kind: :alive))
        report_with_findings([], graph: graph)
      end

      it 'summarizes the current graph observation shape' do
        expect(rendered).to include(
          'Ambiguous definition inputs: 1',
          'alive Repeated#run -> def:v1:first, def:v1:second'
        )
      end
    end

    context 'with ambiguous dynamic evidence' do
      let(:format) { :human }
      let(:report) do
        first = node('Repeated#run', definition_id: 'def:v1:first')
        second = node('Repeated#run', definition_id: 'def:v1:second')
        graph = graph_with(nodes: [first, second])
        graph.apply_result(
          analyzer_result(
            alive_evidences: [
              Necropsy::AliveEvidence.new(node_id: 'Repeated#run', evidence: evidence(kind: :alive))
            ]
          )
        )
        report_with_findings([], graph: graph)
      end

      it 'renders the ambiguous runtime reference and every physical candidate' do
        expect(rendered).to include(
          'Ambiguous runtime references: 1',
          'Repeated#run -> def:v1:first, def:v1:second'
        )
      end
    end

    context 'with an unknown format' do
      let(:format) { :xml }
      let(:report) { report_with_findings([]) }

      it 'raises a helpful error' do
        expect { rendered }.to raise_error(Necropsy::Error, /Unknown report format: xml/)
      end
    end

    context 'with YAML output' do
      let(:format) { :yaml }
      let(:report) { Necropsy.analyze(root: fixture_path('benchmark/dynamic_evidence')) }

      it 'round-trips shared evidence without aliases through the report loader' do
        expect(YAML.safe_load(rendered)).to eq(JSON.parse(report.to_json))
        Dir.mktmpdir do |directory|
          path = File.join(directory, 'report.yml')
          File.write(path, described_class.new(report).render(format: :yml, include_graph: true))

          expect(Necropsy::ArtifactLoader.load_mapping(path)).to eq(JSON.parse(report.to_json(include_graph: true)))
        end
      end
    end

    context 'with JSON output' do
      let(:format) { :json }
      let(:report) { report_with_findings([finding]) }

      it 'writes the same pretty JSON directly to an IO with or without a graph' do
        output = StringIO.new
        reporter = described_class.new(report)
        reporter.write_json(output)
        expect(output.string).to eq("#{rendered}\n")

        output = StringIO.new
        reporter.write_json(output, include_graph: true)
        expect(output.string).to eq("#{report.to_json(include_graph: true)}\n")
      end

      it 'keeps multibyte characters intact when the destination transcodes the JSON' do
        report.graph.observation['label'] = Array.new(2_000) { |index| "#{'字' * 43}#{index}" }
        output = StringIO.new(''.b)
        output.set_encoding('Windows-31J')

        described_class.new(report).write_json(output, include_graph: true)

        expect(output.string).to eq("#{report.to_json(include_graph: true)}\n".encode('Windows-31J'))
      end

      it 'also writes to streams with no flush method' do
        output = String.new
        stream = double
        allow(stream).to receive(:write) { |chunk| output << chunk }

        described_class.new(report).write_json(stream)

        expect(output).to eq("#{rendered}\n")
      end

      it 'omits the graph by default' do
        expect(JSON.parse(rendered)).not_to have_key('graph')
        with_graph = described_class.new(report).render(format: :json, include_graph: true)
        expect(JSON.parse(with_graph)).to include('graph' => include('nodes'))
      end
    end
  end
end
