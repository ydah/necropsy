# frozen_string_literal: true

RSpec.describe Necropsy::Guardrail::Diff do
  it 'keeps project-relative paths intact across whitespace, non-ASCII names and newlines' do
    status = instance_double(Process::Status, success?: true)
    paths = ['app/model.rb', ' lib/価格.rb', "spec/multi\nline_spec.rb", 'trailing.rb ']
    allow(Open3).to receive(:capture3).and_return(["#{paths.join("\0")}\0", '', status])

    expect(described_class.changed_files(root: '/repo', diff_base: 'origin/main')).to eq(paths.to_set)
    expect(Open3).to have_received(:capture3).with(
      'git',
      '-C',
      '/repo',
      'diff',
      '--relative',
      '--name-only',
      '-z',
      'origin/main...HEAD'
    )
  end

  it 'raises a domain error when git diff fails' do
    status = instance_double(Process::Status, success?: false)
    allow(Open3).to receive(:capture3).and_return(['', 'fatal: bad revision', status])

    expect do
      described_class.changed_files(root: '/repo', diff_base: 'main')
    end.to raise_error(Necropsy::Error, /bad revision/)
  end

  context 'with scoped findings' do
    let(:root) { create_project }
    let(:project) { project_for(root) }
    let(:candidate) { finding(id: 'Example#dead', file: 'lib/example.rb') }
    let(:blocked) { finding(id: 'Example#blocked', file: 'lib/example.rb', classification: :blocked) }
    let(:graph) { graph_with(nodes: [candidate.node, blocked.node]) }

    def report_payload(exclude: [], findings: [candidate, blocked])
      Necropsy::Report.new(
        root: root, project: project, graph: graph, findings: findings, report_exclude_paths: exclude
      ).to_h(include_graph: true)
    end

    it 'suppresses finding transitions when path filters change' do
      narrow = report_payload(exclude: ['lib'])
      full = report_payload

      widened = described_class.new(base: narrow, head: full).compare
      narrowed = described_class.new(base: full, head: narrow).compare

      expect(widened).to include(
        'validation' => { 'comparable' => false, 'reasons' => ['report_scope_mismatch'] },
        'newly_unreachable' => [],
        'newly_blocked' => []
      )
      expect(narrowed.fetch('blocker_removed')).to eq([])
    end

    it 'compares reports whose path filters differ only in order or duplication' do
      base = report_payload(exclude: %w[spec examples spec], findings: [])
      head = report_payload(exclude: %w[examples spec])
      result = described_class.new(base: base, head: head).compare

      expect(result.fetch('validation')).to eq('comparable' => true, 'reasons' => [])
      expect(result.fetch('newly_unreachable')).to contain_exactly(include('symbol_id' => 'Example#dead'))
    end

    it 'does not infer transitions from a report with an arbitrary subset of findings' do
      full = report_payload
      partial = report_payload(findings: [])
      partial.dig('artifact_provenance', 'inputs')['findings_partial'] = true

      widened = described_class.new(base: partial, head: full).compare
      narrowed = described_class.new(base: full, head: partial).compare

      expect(widened).to include(
        'validation' => { 'comparable' => false, 'reasons' => ['partial_findings'] },
        'newly_unreachable' => [],
        'newly_blocked' => []
      )
      expect(narrowed).to include('validation' => widened.fetch('validation'), 'blocker_removed' => [])
    end

    it 'rejects malformed finding scope metadata' do
      full = report_payload
      inputs = full.dig('artifact_provenance', 'inputs')

      inputs['report_paths_sha256'] = []
      expect { described_class.new(base: full, head: full) }.to raise_error(Necropsy::Error, /report_paths_sha256/)
      inputs.delete('report_paths_sha256')

      inputs['findings_partial'] = 'false'
      expect { described_class.new(base: full, head: full) }.to raise_error(Necropsy::Error, /findings_partial/)
    end
  end

  it 'treats unavailable configuration digests as missing' do
    report = Necropsy::Report.new(root: '/repo', graph: graph_with(nodes: []), findings: []).to_h(include_graph: true)
    result = described_class.new(base: report, head: report).compare

    expect(result.fetch('validation')).to eq('comparable' => false, 'reasons' => ['configuration_missing'])
  end
end
