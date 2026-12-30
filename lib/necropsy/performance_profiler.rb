# frozen_string_literal: true

require 'json'

module Necropsy
  # Small, dependency-free phase profiler used by benchmark and local analysis.
  # It is opt-in so ordinary reports remain byte-for-byte compatible.
  class PerformanceProfiler
    SCHEMA_VERSION = 1

    def initialize(clock: Process.method(:clock_gettime), rss_reader: nil, allocation_reader: nil)
      @clock = clock
      @rss_reader = rss_reader || method(:process_rss_kb)
      @allocation_reader = allocation_reader || method(:allocated_objects)
      @phases = []
      @peak_rss_kb = nil
    end

    attr_reader :phases

    def measure(name)
      initial_rss = sample(rss_reader)
      initial_allocations = sample(allocation_reader)
      started = clock.call(Process::CLOCK_MONOTONIC)
      value = yield
      elapsed = clock.call(Process::CLOCK_MONOTONIC) - started
      final_allocations = sample(allocation_reader)
      allocated = final_allocations - initial_allocations if initial_allocations && final_allocations
      rss = [initial_rss, sample(rss_reader)].compact.max
      @peak_rss_kb = [@peak_rss_kb, rss].compact.max
      @phases << {
        'name' => name.to_s,
        'wall_time_seconds' => [elapsed, 0].max.round(6),
        'allocated_objects' => [allocated || 0, 0].max,
        'rss_kb' => rss
      }.compact
      value
    end

    def report(counts: {}, scan_cache_status: nil, report_index_size_bytes: nil)
      total_time = @phases.sum { |phase| phase.fetch('wall_time_seconds') }
      total_allocations = @phases.sum { |phase| phase.fetch('allocated_objects') }
      {
        'schema_version' => SCHEMA_VERSION,
        'phases' => @phases.sort_by { |phase| phase.fetch('name') },
        'totals' => {
          'wall_time_seconds' => total_time.round(6),
          'allocated_objects' => total_allocations
        },
        'memory' => {
          'peak_rss_kb' => @peak_rss_kb,
          'rss_status' => @peak_rss_kb ? 'available' : 'unavailable'
        },
        'counts' => normalize_counts(counts),
        'scan_cache_status' => scan_cache_status&.to_s,
        'report_index_size_bytes' => report_index_size_bytes
      }.compact
    end

    private

    attr_reader :clock, :rss_reader, :allocation_reader

    def sample(reader)
      reader.call
    rescue StandardError
      nil
    end

    def normalize_counts(counts)
      Hash(counts).to_h { |key, value| [key.to_s, Integer(value)] }.sort.to_h
    rescue ArgumentError, TypeError
      {}
    end

    def allocated_objects
      GC.stat.fetch(:total_allocated_objects, 0)
    end

    def process_rss_kb
      status_path = '/proc/self/status'
      if File.file?(status_path)
        match = File.read(status_path).match(/^VmRSS:\s+(\d+)\s+kB$/)
        return match[1].to_i if match
      end

      output = IO.popen(['ps', '-o', 'rss=', '-p', Process.pid.to_s], &:read)
      Integer(output.strip, exception: false)
    end
  end
end
