# frozen_string_literal: true

RSpec.describe Necropsy::PerformanceProfiler do
  it 'excludes the cost of sampling memory from phase times and allocations' do
    time = 0
    allocations = 0
    read_memory = lambda do
      time += 2
      allocations += 10
      100
    end
    profiler = described_class.new(clock: ->(*) { time }, rss_reader: read_memory, allocation_reader: -> { allocations })

    profiler.measure('scan') do
      time += 0.25
      allocations += 3
    end

    expect(profiler.report.fetch('totals')).to eq('wall_time_seconds' => 0.25, 'allocated_objects' => 3)
  end

  it 'records deterministic phase timing, allocations, RSS, and counts' do
    clock_values = [1.0, 1.25, 2.0, 2.5]
    allocations = [10, 15, 20, 24]
    rss = [100, 120, 115, 140]
    clock = ->(*) { clock_values.shift }
    allocation_reader = -> { allocations.shift }
    rss_reader = -> { rss.shift }
    profiler = described_class.new(clock: clock, allocation_reader: allocation_reader, rss_reader: rss_reader)

    profiler.measure('scan') { :scan }
    profiler.measure('resolve') { :resolve }
    report = profiler.report(counts: { definitions: 3, edges: 2 }, report_index_size_bytes: 512)

    expect(report).to include(
      'schema_version' => 1,
      'memory' => include('peak_rss_kb' => 140, 'rss_status' => 'available'),
      'counts' => { 'definitions' => 3, 'edges' => 2 },
      'report_index_size_bytes' => 512
    )
    expect(report.fetch('phases')).to include(
      include('name' => 'scan', 'wall_time_seconds' => 0.25, 'allocated_objects' => 5),
      include('name' => 'resolve', 'wall_time_seconds' => 0.5, 'allocated_objects' => 4)
    )
  end

  it 'counts dispatch lookups and measures selection, reference checks and one final scoring pass' do
    files = {
      'lib/example.rb' => 'class Example; def run; helper; helper; end; def helper; end; def send_digest; end; end',
      'config/jobs.yml' => "handler: send_digest\n"
    }
    with_project(files: files) do |root|
      profile = Necropsy.analyze(root: root, profile: true).performance_profile

      expect(profile.fetch('counts')).to include('resolution_cache_hits' => 1, 'resolution_cache_misses' => 1)
      phases = profile.fetch('phases').map { |phase| phase.fetch('name') }
      expect(phases).to include(
        'refresh_derived_state', 'load_graph', 'candidate_selection', 'reference_barrier', 'scoring', 'analysis_health'
      )
      expect(phases.grep(/scoring/)).to eq(['scoring'])
    end
  end

  it 'reports a cold miss and a subsequent on-disk scan cache hit' do
    with_project(files: { 'lib/example.rb' => 'class Example; end' }) do |root|
      first = Necropsy.analyze(root: root, profile: true)
      second = Necropsy.analyze(root: root, profile: true)

      expect(first.performance_profile.fetch('scan_cache_status')).to eq('miss')
      expect(second.performance_profile.fetch('scan_cache_status')).to eq('hit')
    end
  end

  it 'distinguishes a disabled scan cache from a cache that cannot be written' do
    files = { 'lib/example.rb' => 'class Example; end' }
    with_project(files: files, config: { cache: { enabled: false } }) do |root|
      profile = Necropsy.analyze(root: root, profile: true).performance_profile
      expect(profile.fetch('scan_cache_status')).to eq('disabled')
    end
    with_project(files: files, config: { cache: { path: 'lib/example.rb/scan.json' } }) do |root|
      profile = Necropsy.analyze(root: root, profile: true).performance_profile
      expect(profile.fetch('scan_cache_status')).to eq('unavailable')
    end
  end

  it 'exposes an opt-in profile on analysis reports' do
    report = Necropsy.analyze(root: fixture_path('sample_project'), profile: true)

    expect(report.performance_profile).to include(
      'schema_version' => 1,
      'counts' => include('definitions', 'call_sites', 'edges', 'blockers')
    )
    expect(report.to_h.fetch('diagnostics')).to include('performance' => report.performance_profile)
  end
end
