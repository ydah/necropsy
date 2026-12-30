# frozen_string_literal: true

RSpec.describe Necropsy::Cache::ScanCache do
  it 'stores and reloads scan results when metadata matches' do
    source = 'class CachedSample; def run; helper; end; def helper; end; end'
    with_project(files: { 'app/sample.rb' => source }) do |root|
      project = project_for(root)
      cache = described_class.new(project: project)
      calls = 0

      first = cache.fetch(project.ruby_files) do
        calls += 1
        Necropsy::AstScanner.new(project: project, files: project.ruby_files).scan
      end
      second = described_class.new(project: project).fetch(project.ruby_files) do
        calls += 1
        raise 'cache miss'
      end

      expect(calls).to eq(1)
      expect(second.nodes.map(&:id)).to eq(first.nodes.map(&:id))
      expect(second.call_sites.map(&:to_h)).to eq(first.call_sites.map(&:to_h))
      expect(second.call_sites.map(&:call_site_id)).to all(match(/\Acall:v1:[0-9a-f]{64}\z/))
      expect(second.file_statuses).to eq(first.file_statuses)
      expect(second.source_errors).to eq(first.source_errors)
      payload = JSON.parse(File.read(File.join(root, '.necropsy_cache/scan.json')))
      expect(payload).to include('version' => described_class::VERSION)
      expect(payload.dig('scan_result', 'call_sites', 0)).to include(
        'call_site_id' => first.call_sites.first.call_site_id,
        'caller_definition_id' => first.call_sites.first.caller_definition_id
      )
    end
  end

  it 'invalidates the cache when configuration changes' do
    with_project(files: { 'app/sample.rb' => 'class CacheFactory; end; CacheFactory.spawn' }) do |root|
      first = scan_project(root)
      write_project_file(root, '.necropsy.yml', { rta: { factory_methods: ['spawn'] } }.to_yaml)
      second = scan_project(root)

      expect(first.instantiated_classes).not_to include('CacheFactory')
      expect(second.instantiated_classes).to include('CacheFactory')
    end
  end

  it 'reuses cached results after a timestamp-only change' do
    with_project(files: { 'lib/sample.rb' => 'class TouchedCache; def run; end; end' }) do |root|
      first = scan_project(root)
      path = File.join(root, 'lib/sample.rb')
      timestamp = File.mtime(path) + 60
      File.utime(timestamp, timestamp, path)

      expect(Necropsy::AstScanner).not_to receive(:new).and_call_original
      expect(scan_project(root)).to eq(first)
    end
  end

  it 'rescans when the serialized result is absent or incomplete' do
    with_project(files: { 'lib/sample.rb' => 'class TruncatedCache; def run; end; end' }) do |root|
      first = scan_project(root)
      path = File.join(root, '.necropsy_cache/scan.json')
      payload = JSON.parse(File.read(path))
      data = payload.fetch('scan_result')
      invalid_payloads = [
        JSON.generate(payload.except('scan_result')),
        JSON.generate(payload.merge('scan_result' => data.except('nodes'))),
        JSON.generate(payload.merge('scan_result' => data.merge('nodes' => nil))),
        JSON.generate(payload.merge('scan_result' => data.merge('nodes' => []))),
        JSON.generate(payload.merge('scan_result' => data.merge('file_statuses' => {}))),
        JSON.generate(payload.merge('scan_result' => data.merge('file_statuses' => { 'lib/sample.rb' => 'failed' }))),
        JSON.generate(payload).chop
      ]

      invalid_payloads.each do |truncated|
        File.write(path, truncated)

        expect(scan_project(root)).to eq(first)
        expect(JSON.parse(File.read(path))).to eq(payload)
      end
    end
  end

  it 'scans the source when its cache fingerprint cannot be read' do
    with_project(files: { 'lib/sample.rb' => 'class UnreadableDigest; def run; end; end' }) do |root|
      expected = scan_project(root)
      allow(Digest::SHA256).to receive(:file).with(File.join(root, 'lib/sample.rb')).and_raise(IOError, 'read failed')
      project = project_for(root)

      expect(Necropsy::AstScanner).to receive(:new).and_call_original
      expect(project.scan_result).to eq(expected)
      expect(project.scan_cache_status).to eq(:unavailable)
    end
  end

  [[1], [2], [1, 2]].product([Errno::EACCES, IOError]).each do |failed_reads, failure|
    it "does not cache #{failure} on pass #{failed_reads.join(' and ')}" do
      with_project(files: { 'lib/sample.rb' => 'class UnreadableSource; def run; end; end' }) do |root|
        path = File.join(root, 'lib/sample.rb')
        reads = 0
        allow(File).to receive(:read).and_call_original
        allow(File).to receive(:read).with(path).and_wrap_original do |read, file|
          reads += 1
          raise failure, file if failed_reads.include?(reads)

          read.call(file)
        end

        report = Necropsy.analyze(root: root, profile: true)
        expect(report.graph.file_statuses).to eq('lib/sample.rb' => :failed)
        expect(report.graph.source_errors.map(&:type)).to eq([failure.name.to_sym])
        expect(report.graph.uncertainties('file:lib/sample.rb')).to include(match(/Could not parse/))
        expect(report.analysis_health.status).to eq(:invalid)
        expect(report.performance_profile.fetch('scan_cache_status')).to eq('unavailable')
        expect(File.exist?(File.join(root, '.necropsy_cache/scan.json'))).to be(false)
        expect(scan_project(root).file_statuses).to eq('lib/sample.rb' => :complete)
      end
    end
  end

  it 'invalidates a same-size edit even when the mtime is restored' do
    with_project(files: { 'app/sample.rb' => 'class SameSizeCache; def old; end; end' }) do |root|
      project = project_for(root)
      project.scan_result
      path = File.join(root, 'app/sample.rb')
      original_mtime = File.mtime(path)
      write_project_file(root, 'app/sample.rb', 'class SameSizeCache; def new; end; end')
      File.utime(original_mtime, original_mtime, path)

      refreshed = project_for(root).scan_result

      expect(refreshed.nodes.map(&:name)).to include('new')
      expect(refreshed.nodes.map(&:name)).not_to include('old')
    end
  end

  it 'writes the cache through an atomic temporary path' do
    with_project(files: { 'app/sample.rb' => 'class AtomicCache; end' }) do |root|
      project_for(root).scan_result

      cache_path = File.join(root, '.necropsy_cache/scan.json')
      expect(File.file?(cache_path)).to be(true)
      expect(Dir.glob("#{cache_path}.tmp-*")).to be_empty
    end
  end

  it 'does not retry the scan block when the scan itself raises a system error' do
    with_project(files: { 'app/sample.rb' => 'class SingleScan; end' }) do |root|
      project = project_for(root)
      calls = 0

      expect do
        described_class.new(project: project).fetch(project.ruby_files) do
          calls += 1
          raise Errno::EIO, 'scan failed'
        end
      end.to raise_error(Errno::EIO, /scan failed/)
      expect(calls).to eq(1)
    end
  end

  it 'invalidates the project scan when a non-Ruby reference file changes' do
    config = { paths: { analyze: ['lib/**'], reference: ['**/*'] } }
    with_project(
      files: { 'lib/sample.rb' => 'class ReferenceCache; end', 'config/jobs.yml' => "job: one\n" },
      config: config
    ) do |root|
      calls = 0
      first_project = project_for(root)
      first = described_class.new(project: first_project).fetch(first_project.cache_files) do
        calls += 1
        scan_result(nodes: [], scope_diagnostics: { 'revision' => 'first' })
      end
      write_project_file(root, 'config/jobs.yml', "job: a-longer-value\n")
      second_project = project_for(root)
      second = described_class.new(project: second_project).fetch(second_project.cache_files) do
        calls += 1
        scan_result(nodes: [], scope_diagnostics: { 'revision' => 'second' })
      end

      expect(calls).to eq(2)
      expect(first.scope_diagnostics).to eq('revision' => 'first')
      expect(second.scope_diagnostics).to eq('revision' => 'second')
    end
  end

  it 'excludes a custom cache output from repository reference metadata' do
    config = { cache: { path: 'cache/scan.json' } }
    with_project(files: { 'lib/sample.rb' => 'class CustomCache; end' }, config: config) do |root|
      first = project_for(root).scan_result
      second_project = project_for(root)

      expect(second_project.reference_files).not_to include(File.join(root, 'cache/scan.json'))
      expect(Necropsy::AstScanner).not_to receive(:new)
      expect(second_project.scan_result).to eq(first)
    end
  end

  it 'invalidates cached scope diagnostics when an ignored symlink is added or removed' do
    Dir.mktmpdir do |outside|
      outside_source = File.join(outside, 'external.rb')
      File.write(outside_source, 'class External; end')
      with_project(files: { 'lib/sample.rb' => 'class SymlinkCache; end' }) do |root|
        first = project_for(root).scan_result
        link = File.join(root, 'external.rb')
        File.symlink(outside_source, link)
        second = project_for(root).scan_result
        File.unlink(link)
        third = project_for(root).scan_result

        expect(first.scope_diagnostics.fetch('ignored_symlinks')).to eq([])
        expect(second.scope_diagnostics.fetch('ignored_symlinks')).to eq(['external.rb'])
        expect(third.scope_diagnostics.fetch('ignored_symlinks')).to eq([])
      end
    end
  end

  it 'invalidates cached scope diagnostics when Ruby files appear outside both scopes' do
    config = { paths: { analyze: ['lib/**'], reference: ['lib/**'] } }
    with_project(files: { 'lib/sample.rb' => 'class ScopedCache; end' }, config: config) do |root|
      first = project_for(root).scan_result
      write_project_file(root, 'app/caller.rb', 'ScopedCache.new')
      second = nil
      expect { second = project_for(root).scan_result }.to output(
        /paths.reference excludes Ruby files that may contain runtime callers/
      ).to_stderr

      expect(first.scope_diagnostics.dig('potential_callers_outside_reference', 'count')).to eq(0)
      expect(second.scope_diagnostics.dig('potential_callers_outside_reference', 'samples')).to eq(
        ['app/caller.rb']
      )
    end
  end

  it 'round-trips the full scan result including symbolic source error types' do
    source = "class CachedRecovery\n  def retained; end\n  def broken(\nend\n"

    with_project(files: { 'app/recovered.rb' => source }) do |root|
      project = project_for(root)
      first = described_class.new(project: project).fetch(project.ruby_files) do
        Necropsy::AstScanner.new(project: project, files: project.ruby_files).scan
      end
      second = described_class.new(project: project).fetch(project.ruby_files) do
        raise 'cache miss'
      end

      expect(first.source_errors.first.type).to be_a(Symbol)
      expect(second).to eq(first)
    end
  end

  it 'round-trips physical definition identity fields' do
    with_project(files: { 'app/sample.rb' => 'class CachedDefinition; end' }) do |root|
      project = project_for(root)
      cache = described_class.new(project: project)
      definition = node(
        'CachedDefinition#run',
        file: 'app/sample.rb',
        definition_id: 'def:v1:physical',
        body_digest: 'body-digest', ordinal: 2
      )
      first = cache.fetch(project.ruby_files) do
        scan_result(
          nodes: [definition],
          source_domains: { 'app/sample.rb' => :reference },
          scope_diagnostics: { 'reference_only_ruby_files' => ['app/sample.rb'] }
        )
      end
      second = described_class.new(project: project).fetch(project.ruby_files) { raise 'cache miss' }
      payload = JSON.parse(File.read(File.join(root, '.necropsy_cache/scan.json')))

      expect(second).to eq(first)
      expect(second.nodes.first).to have_attributes(
        symbol_id: 'CachedDefinition#run', definition_id: 'def:v1:physical',
        body_digest: 'body-digest', ordinal: 2
      )
      expect(second.source_domains).to eq('app/sample.rb' => :reference)
      expect(second.scope_diagnostics).to eq('reference_only_ruby_files' => ['app/sample.rb'])
      expect(payload.dig('scan_result', 'nodes', 0)).to include(
        'id' => 'CachedDefinition#run',
        'symbol_id' => 'CachedDefinition#run',
        'definition_id' => 'def:v1:physical',
        'body_digest' => 'body-digest',
        'ordinal' => 2
      )
    end
  end

  it 'round-trips lookup signatures, eigenclass ancestry, and semantic blockers' do
    source = <<~RUBY
      module CachedMix
      end
      class CachedLookup
        class << self
          include CachedMix
        end
        def render(value, mode:)
        end
        include Object.const_get('RuntimeMix')
      end
      using CachedMix
    RUBY

    with_project(files: { 'app/lookup.rb' => source }) do |root|
      first = project_for(root).scan_result
      second = project_for(root).scan_result
      definition = first.nodes.find { |node| node.symbol_id == 'CachedLookup#render' }
      cached_info = second.class_infos.find { |info| info.id == 'CachedLookup' }

      expect(second).to eq(first)
      expect(second.method_signatures.fetch(definition.graph_id)).to include(
        'complete' => true,
        'minimum_positionals' => 1,
        'maximum_positionals' => 1,
        'required_keywords' => ['mode']
      )
      expect(cached_info.singleton_includes).to eq(['CachedMix'])
      expect(second.semantic_blockers.map(&:kind)).to include(:dynamic_ancestry, :unsupported_refinement)
    end
  end

  it 'discards malformed test ancestry before it can reach dispatch' do
    with_project(files: { 'lib/sample.rb' => 'class Sample; end' }) do |root|
      first = scan_project(root)
      path = File.join(root, '.necropsy_cache/scan.json')
      payload = JSON.parse(File.read(path))
      payload.fetch('scan_result').fetch('class_infos').first['test_relations'] = { 'includes' => 'Bad' }
      File.write(path, JSON.generate(payload))

      expect(scan_project(root)).to eq(first)
    end
  end

  it 'derives test lookup from the current graph instead of trusting cached edges' do
    files = {
      'lib/sample.rb' => 'module Fake; def run = :fake; end; class Host; def self.start = new.run; end',
      'spec/host_spec.rb' => 'Host.prepend Fake; Host.start'
    }
    with_project(files: files) do |root|
      first = scan_project(root)
      path = File.join(root, '.necropsy_cache/scan.json')
      payload = JSON.parse(File.read(path))
      site = payload.fetch('scan_result').fetch('call_sites').find { |call| call['message'] == 'run' }
      expect(site.dig('metadata', 'derived_via')).to be_nil
      site.fetch('metadata')['derived_via'] = 'test_mixin'
      File.write(path, JSON.generate(payload))

      expect(scan_project(root)).to eq(first)
    end
  end

  it 'falls back to a fresh scan when a legacy cache version is present' do
    with_project(files: { 'app/sample.rb' => 'class LegacyCache; def run = helper; def helper; end; end' }) do |root|
      project = project_for(root)
      cache_path = File.join(root, '.necropsy_cache/scan.json')
      calls = 0
      scan = lambda do
        calls += 1
        Necropsy::AstScanner.new(project: project, files: project.ruby_files).scan
      end

      described_class.new(project: project).fetch(project.ruby_files, &scan)
      payload = JSON.parse(File.read(cache_path))
      payload.fetch('scan_result').fetch('call_sites').first['call_site_id'] = 'call:v1:legacy-canonicalizer'
      File.write(cache_path, JSON.generate(payload.merge('version' => described_class::VERSION - 1)))
      result = described_class.new(project: project).fetch(project.ruby_files, &scan)

      expect(calls).to eq(2)
      expect(result.file_statuses).to eq('app/sample.rb' => :complete)
      expect(result.call_sites.first.call_site_id).not_to eq('call:v1:legacy-canonicalizer')
      rewritten = JSON.parse(File.read(cache_path))
      expect(rewritten.fetch('version')).to eq(described_class::VERSION)
      expect(rewritten.dig('scan_result', 'call_sites', 0, 'call_site_id')).to eq(
        result.call_sites.first.call_site_id
      )
    end
  end

  it 'stores shared subarrays once per argument and preserves nested callbacks on a cache hit' do
    sizes = [3, 6].map do |depth|
      pattern = (depth + 1).times.reduce('callback') { |item, _| "(#{item}, _)" }
      source = <<~RUBY
        class Callback
          def to_proc = ->(item) { item }
        end
        class Consumer
          def self.take(#{pattern}) = [1].map(&callback)
        end
        root = []
        root << Callback.new
        #{depth.times.map { 'row = []; row.push(root, root, root, root); root = row' }.join("\n")}
        Consumer.take(root)
      RUBY
      with_project(files: { 'bin/run.rb' => source }) do |root|
        cold = project_for(root)
        cold.scan_result
        warm = project_for(root)
        call = warm.scan_result.call_sites.find { |site| site.message == 'take' }
        expect(warm.scan_cache_status).to eq(:hit)
        report = Necropsy.analyze(root: root)
        expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Callback#to_proc')
        JSON.generate(call.to_h).bytesize
      end
    end

    expect(sizes.last).to be < 3 * sizes.first
  end

  [
    ['[row, row, row, row]', 'row.first'],
    ['{ a: row, b: row, c: row, d: row }', 'consume(row)'],
    ['[row, row, row, row]', 'consume([-> { row }])']
  ].each do |container, call|
    it "keeps #{call} compact for shared #{container} literals" do
      sizes = [2, 4].map do |depth|
        source = "row = [Item.new]\n#{"row = #{container}\n" * depth}#{call}"
        with_project(files: { 'bin/run.rb' => source }) do |root|
          scan = project_for(root).scan_result
          JSON.generate(scan.call_sites.map(&:to_h)).bytesize
        end
      end
      expect(sizes.last).to be < 3 * sizes.first
    end
  end
end
