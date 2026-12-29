# frozen_string_literal: true

require 'necropsy/bench/seed_runner'
require 'open3'
require 'stringio'

RSpec.describe Necropsy::Bench::SeedRunner do
  it 'explicitly skips unavailable corpora and comparison tools' do
    with_project(files: {
                   'labels.yml' => { 'schema_version' => 1, 'labels' => [] }.to_yaml,
                   'manifest.yml' => {
                     'schema_version' => 1,
                     'repository_root' => '.',
                     'golden_dir' => 'golden',
                     'labels' => 'labels.yml',
                     'minimum_reviewed_labels' => 0,
                     'corpora' => {
                       'external' => { 'path_env' => 'NECROPSY_MISSING_CORPUS', 'revision' => 'pinned' }
                     },
                     'tools' => {
                       'necropsy' => { 'version' => 'test' },
                       'missing_tool' => { 'command' => ['definitely-not-a-necropsy-tool'], 'version' => 'pinned' }
                     }
                   }.to_yaml
                 }) do |root|
      output = File.join(root, 'output')
      io = StringIO.new
      result = described_class.new(
        manifest_path: File.join(root, 'manifest.yml'),
        output_dir: output,
        io: io
      ).call

      expect(result.fetch('corpora').first).to include('status' => 'skipped')
      expect(result.fetch('diagnostics')).to include(
        match(/external skipped: corpus unavailable/),
        match(/missing_tool skipped: .*executable.*not found/)
      )
      expect(io.string).to include('external skipped')
      expect(JSON.parse(File.read(File.join(output, 'summary.json')))).to eq(result)
    end
  end

  it 'requires an audit reason before replacing golden files' do
    with_project(files: {
                   'labels.yml' => { 'labels' => [] }.to_yaml,
                   'manifest.yml' => {
                     'schema_version' => 1,
                     'repository_root' => '.',
                     'golden_dir' => 'golden',
                     'labels' => 'labels.yml',
                     'minimum_reviewed_labels' => 0,
                     'corpora' => {},
                     'tools' => { 'necropsy' => {} }
                   }.to_yaml
                 }) do |root|
      runner = described_class.new(
        manifest_path: File.join(root, 'manifest.yml'),
        output_dir: File.join(root, 'output'),
        io: StringIO.new
      )

      expect { runner.call(update_golden_reason: '  ') }.to raise_error(
        Necropsy::Error, /requires a non-empty reason/
      )
    end
  end

  it 'fails a pinned Git corpus whose HEAD does not match the manifest' do
    with_project(files: {
                   'labels.yml' => { 'labels' => [] }.to_yaml,
                   'manifest.yml' => {
                     'schema_version' => 1,
                     'repository_root' => '.',
                     'golden_dir' => 'golden',
                     'labels' => 'labels.yml',
                     'minimum_reviewed_labels' => 0,
                     'corpora' => { 'pinned' => { 'path' => '.', 'git_commit' => 'expected' } },
                     'tools' => { 'necropsy' => {} }
                   }.to_yaml
                 }) do |root|
      result = described_class.new(
        manifest_path: File.join(root, 'manifest.yml'),
        output_dir: File.join(root, 'output'),
        io: StringIO.new,
        analyzer: ->(*) { raise 'analysis must not run' },
        revision_reader: ->(*) { 'different' }
      ).call

      expect(result.fetch('corpora').first).to include('status' => 'failed')
      expect(result.fetch('diagnostics')).to include(match(/expected Git HEAD expected, got different/))
    end
  end

  it 'fails a pinned Git corpus with tracked working-tree changes' do
    with_project(files: {
                   'labels.yml' => { 'labels' => [] }.to_yaml,
                   'manifest.yml' => {
                     'schema_version' => 1,
                     'repository_root' => '.',
                     'golden_dir' => 'golden',
                     'labels' => 'labels.yml',
                     'minimum_reviewed_labels' => 0,
                     'corpora' => { 'pinned' => { 'path' => '.', 'git_commit' => 'expected' } },
                     'tools' => { 'necropsy' => {} }
                   }.to_yaml
                 }) do |root|
      result = described_class.new(
        manifest_path: File.join(root, 'manifest.yml'),
        output_dir: File.join(root, 'output'),
        io: StringIO.new,
        analyzer: ->(*) { raise 'analysis must not run' },
        revision_reader: ->(*) { 'expected' },
        dirty_reader: ->(*) { true }
      ).call

      expect(result.fetch('corpora').first).to include('status' => 'failed')
      expect(result.fetch('diagnostics')).to include(match(/tracked Git changes present/))
    end
  end

  it 'preserves existing golden files when a required corpus was not generated' do
    with_project(files: {
                   'labels.yml' => { 'labels' => [] }.to_yaml,
                   'golden/candidate_union.json' => "existing golden\n",
                   'manifest.yml' => {
                     'schema_version' => 1,
                     'repository_root' => '.',
                     'golden_dir' => 'golden',
                     'labels' => 'labels.yml',
                     'minimum_reviewed_labels' => 0,
                     'corpora' => {
                       'external' => { 'required' => true, 'path_env' => 'NECROPSY_REQUIRED_MISSING' }
                     },
                     'tools' => { 'necropsy' => {} }
                   }.to_yaml
                 }) do |root|
      runner = described_class.new(
        manifest_path: File.join(root, 'manifest.yml'),
        output_dir: File.join(root, 'output'),
        io: StringIO.new
      )

      expect do
        runner.call(update_golden_reason: 'must not apply')
      end.to raise_error(Necropsy::Error, /required corpora were not generated: external/)
      expect(File.read(File.join(root, 'golden/candidate_union.json'))).to eq("existing golden\n")
    end
  end

  it 'identifies the running engine and retains the manifest version for supplied reports' do
    manifest = {
      'schema_version' => 1, 'repository_root' => '.', 'golden_dir' => 'golden',
      'labels' => 'labels.yml', 'minimum_reviewed_labels' => 0,
      'corpora' => { 'fixture' => { 'path' => '.' } },
      'tools' => { 'necropsy' => { 'version' => 'snapshot' } }
    }
    files = { 'labels.yml' => { 'labels' => [] }.to_yaml, 'manifest.yml' => manifest.to_yaml,
              'lib/sample.rb' => "class VersionSeed; end\n" }
    with_project(files: files) do |root|
      output = File.join(root, 'output')
      options = { manifest_path: File.join(root, 'manifest.yml'), output_dir: output, io: StringIO.new }
      version = lambda do |analyzer|
        described_class.new(**options, analyzer: analyzer).call
        JSON.parse(File.read(File.join(output, 'candidate_union.json'))).dig('tool_runs', 'necropsy', 'version')
      end

      expect(version.call(nil)).to eq(Necropsy::VERSION)
      expect(version.call(->(*) { report_with_findings([]) })).to eq('snapshot')
    end
  end

  it 'reports unavailable RSS without presenting it as a peak measurement' do
    with_project(files: {
                   'labels.yml' => { 'labels' => [] }.to_yaml,
                   'lib/sample.rb' => "class RssSeed; def dead; end; end\n",
                   'manifest.yml' => {
                     'schema_version' => 1,
                     'repository_root' => '.',
                     'golden_dir' => 'golden',
                     'labels' => 'labels.yml',
                     'minimum_reviewed_labels' => 0,
                     'corpora' => { 'fixture' => { 'path' => '.' } },
                     'tools' => { 'necropsy' => {} }
                   }.to_yaml
                 }) do |root|
      result = described_class.new(
        manifest_path: File.join(root, 'manifest.yml'),
        output_dir: File.join(root, 'output'),
        io: StringIO.new,
        rss_reader: -> {}
      ).call
      performance = result.fetch('corpora').first.fetch('performance')

      expect(performance).to include('rss_status' => 'unavailable')
      expect(performance).not_to have_key('peak_rss_kb')
      expect(result.fetch('diagnostics')).to include(match(/RSS unavailable/))
    end
  end

  it 'retains the opt-in analysis profile as benchmark performance metadata' do
    with_project(files: {
                   'labels.yml' => { 'labels' => [] }.to_yaml,
                   'lib/sample.rb' => "class ProfileSeed; def dead; end; end\n",
                   'manifest.yml' => {
                     'schema_version' => 1,
                     'repository_root' => '.',
                     'golden_dir' => 'golden',
                     'labels' => 'labels.yml',
                     'minimum_reviewed_labels' => 0,
                     'corpora' => { 'fixture' => { 'path' => '.' } },
                     'tools' => { 'necropsy' => {} }
                   }.to_yaml
                 }) do |root|
      profile = { 'schema_version' => 1, 'counts' => { 'definitions' => 1 } }
      report = report_with_findings([])
      allow(report).to receive(:performance_profile).and_return(profile)
      result = described_class.new(
        manifest_path: File.join(root, 'manifest.yml'),
        output_dir: File.join(root, 'output'),
        io: StringIO.new,
        analyzer: ->(*) { report },
        rss_reader: -> { { 'process_rss_kb' => 1 } }
      ).call

      expect(result.dig('corpora', 0, 'performance', 'analysis_profile')).to eq(profile)
    end
  end

  it 'records p95, maximum, allocation, and artifact distributions across repeated samples' do
    with_project(files: {
                   'labels.yml' => { 'labels' => [] }.to_yaml,
                   'manifest.yml' => {
                     'schema_version' => 1,
                     'repository_root' => '.',
                     'golden_dir' => 'golden',
                     'labels' => 'labels.yml',
                     'minimum_reviewed_labels' => 0,
                     'performance_samples' => 3,
                     'corpora' => { 'fixture' => { 'path' => '.' } },
                     'tools' => { 'necropsy' => {} }
                   }.to_yaml
                 }) do |root|
      times = [0.0, 1.0, 2.0, 4.0, 5.0, 8.0]
      reports = [10, 20, 30].map do |allocations|
        report = report_with_findings([finding(id: "Sample#dead_#{allocations}")])
        allow(report).to receive(:performance_profile).and_return(
          { 'totals' => { 'allocated_objects' => allocations } }
        )
        report
      end
      output = File.join(root, 'output')
      runner = described_class.new(
        manifest_path: File.join(root, 'manifest.yml'),
        output_dir: output,
        io: StringIO.new,
        analyzer: ->(*) { reports.shift },
        clock: ->(*) { times.shift },
        rss_reader: -> { { 'process_rss_kb' => 100, 'rss_kind' => 'current', 'rss_scope' => 'process' } }
      )
      allow(runner).to receive(:performance_distribution).and_wrap_original do |distribution, measurements|
        expect(measurements.flat_map(&:values)).not_to include(be_a(Necropsy::Report))
        distribution.call(measurements)
      end

      result = runner.call
      performance = result.dig('corpora', 0, 'performance')

      expect(performance).to include(
        'sample_count' => 3,
        'wall_time_seconds' => 2.0,
        'wall_time_p95_seconds' => 3.0,
        'wall_time_max_seconds' => 3.0,
        'allocated_objects_p95' => 30,
        'allocated_objects_max' => 30
      )
      expect(performance.fetch('artifact_size_p95_bytes')).to be_positive
      expect(performance.fetch('artifact_size_max_bytes')).to be_positive
      expect(performance.fetch('analysis_profile')).to eq('totals' => { 'allocated_objects' => 30 })
      findings = JSON.parse(File.read(File.join(output, 'reports', 'fixture.json'))).fetch('findings')
      expect(findings).to contain_exactly(a_hash_including('id' => 'Sample#dead_30'))
    end
  end

  it 'enforces precision, candidate yield, and measured default-feature improvement when configured' do
    with_project(files: {
                   'labels.yml' => {
                     'labels' => [{ 'corpus' => 'fixture', 'id' => 'Measured#dead', 'value' => 'dead',
                                    'rationale' => 'reviewed', 'reviewer' => 'maintainer' }]
                   }.to_yaml,
                   'manifest.yml' => {
                     'schema_version' => 1,
                     'repository_root' => '.',
                     'golden_dir' => 'golden',
                     'labels' => 'labels.yml',
                     'minimum_reviewed_labels' => 1,
                     'precision_gate' => {
                       'minimum_precision' => 0.9,
                       'default_features' => ['receiver_flow']
                     },
                     'corpora' => { 'fixture' => { 'path' => '.' } },
                     'tools' => { 'necropsy' => {} }
                   }.to_yaml
                 }) do |root|
      candidate = finding(id: 'Measured#dead').with(
        node: node('Measured#dead', definition_id: 'def:measured', file: 'lib/measured.rb')
      )
      ablation = {
        'receiver_flow' => {
          'on' => { 'candidate_count' => 1 },
          'off' => { 'candidate_count' => 0 },
          'difference' => { 'candidate_precision' => 0.0, 'candidate_count' => 1 }
        }
      }
      result = described_class.new(
        manifest_path: File.join(root, 'manifest.yml'),
        output_dir: File.join(root, 'output'),
        io: StringIO.new,
        analyzer: ->(*) { report_with_findings([candidate]) },
        feature_ablation: ablation,
        rss_reader: -> { { 'process_rss_kb' => 1 } }
      ).call

      expect(result.fetch('precision_gate')).to include('enforced' => true, 'passed' => true)
      expect(result.dig('precision_gate', 'checks')).to eq(
        'precision' => true,
        'candidate_yield' => true,
        'default_features_evaluated' => true,
        'default_features_improve' => true
      )
    end
  end

  it 'fails the configured precision gate when a default feature was not evaluated' do
    with_project(files: {
                   'labels.yml' => {
                     'labels' => [{ 'corpus' => 'fixture', 'id' => 'Measured#dead', 'value' => 'dead',
                                    'rationale' => 'reviewed', 'reviewer' => 'maintainer' }]
                   }.to_yaml,
                   'manifest.yml' => {
                     'schema_version' => 1,
                     'repository_root' => '.',
                     'golden_dir' => 'golden',
                     'labels' => 'labels.yml',
                     'minimum_reviewed_labels' => 1,
                     'precision_gate' => {
                       'minimum_precision' => 0.9,
                       'default_features' => ['receiver_flow']
                     },
                     'corpora' => { 'fixture' => { 'path' => '.' } },
                     'tools' => { 'necropsy' => {} }
                   }.to_yaml
                 }) do |root|
      candidate = finding(id: 'Measured#dead').with(
        node: node('Measured#dead', definition_id: 'def:measured', file: 'lib/measured.rb')
      )
      result = described_class.new(
        manifest_path: File.join(root, 'manifest.yml'),
        output_dir: File.join(root, 'output'),
        io: StringIO.new,
        analyzer: ->(*) { report_with_findings([candidate]) },
        rss_reader: -> { { 'process_rss_kb' => 1 } }
      ).call

      expect(result.dig('precision_gate', 'passed')).to be(false)
      expect(result.dig('precision_gate', 'checks', 'default_features_evaluated')).to be(false)
    end
  end

  it 'binds golden updates to a reason and artifact digests' do
    with_project(files: {
                   'labels.yml' => { 'labels' => [] }.to_yaml,
                   'manifest.yml' => {
                     'schema_version' => 1,
                     'repository_root' => '.',
                     'golden_dir' => 'golden',
                     'labels' => 'labels.yml',
                     'minimum_reviewed_labels' => 0,
                     'corpora' => {},
                     'tools' => { 'necropsy' => {} }
                   }.to_yaml
                 }) do |root|
      runner = described_class.new(
        manifest_path: File.join(root, 'manifest.yml'),
        output_dir: File.join(root, 'output'),
        io: StringIO.new
      )
      updated = runner.call(update_golden_reason: 'reviewed drift')
      expect(updated.dig('golden', 'status')).to eq('match')

      golden = File.join(root, 'golden/candidate_union.json')
      File.write(golden, "#{File.read(golden)} ")
      drifted = runner.call

      expect(drifted.dig('golden', 'status')).to eq('invalid')
      expect(drifted.dig('golden', 'differences')).to include('candidate_union.json')
    end
  end

  it 'exits nonzero and displays status when golden output is missing' do
    with_project(files: {
                   'labels.yml' => { 'labels' => [] }.to_yaml,
                   'manifest.yml' => {
                     'schema_version' => 1,
                     'repository_root' => '.',
                     'golden_dir' => 'golden',
                     'labels' => 'labels.yml',
                     'minimum_reviewed_labels' => 0,
                     'corpora' => {},
                     'tools' => { 'necropsy' => {} }
                   }.to_yaml
                 }) do |root|
      command = [RbConfig.ruby, File.expand_path('../../../bench/run.rb', __dir__), '--manifest',
                 File.join(root, 'manifest.yml'), '--output', File.join(root, 'output')]
      stdout, _stderr, status = Open3.capture3(*command)

      expect(status).not_to be_success
      expect(stdout).to include('golden: missing')
    end
  end
end
