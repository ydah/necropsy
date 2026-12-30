# frozen_string_literal: true

require 'necropsy/cli'

RSpec.describe 'NDJSON report input' do
  let(:root) do
    create_project(files: {
                     'lib/sample.rb' => "class Sample\n  def dead = 1\nend\n",
                     'bin/app.rb' => "require_relative '../lib/sample'\nSample.new.dead\n"
                   })
  end
  let(:directory) { create_project }
  let(:report) { Necropsy.analyze(root: root) }
  let(:records) { Necropsy::Reporter.new(report).each_ndjson.to_a }
  let(:path) { File.join(directory, 'stream') }

  def write_stream(lines)
    File.write(path, lines.join("\n"))
  end

  def compare(base, head)
    Necropsy::Guardrail::Diff.compare_reports(base_path: base, head_path: head)
  end

  it 'preserves graph witnesses in either direction alongside single-document reports' do
    base = File.join(directory, 'base.json')
    head = File.join(directory, 'head.yml')
    File.write(base, report.to_json(include_graph: true))
    write_stream(records)
    File.write(File.join(root, 'bin/app.rb'), "require_relative '../lib/sample'\nSample.new\n")
    File.write(head, Necropsy.analyze(root: root).to_yaml(include_graph: true))

    result = compare(base, head)
    expect(result.fetch('newly_unreachable')).to contain_exactly(include('removed_incoming_edges' => include(a_hash_including('caller_id'))))
    expect(compare(path, head)).to eq(result)
    expect(compare(head, path)).to eq(compare(head, base))
  end

  it 'uses resolution records in feedback and full findings in removal plans' do
    File.write(File.join(root, 'bin/app.rb'), "require_relative '../lib/sample'\nSample.new\n")
    write_stream(records)
    source = File.join(directory, 'static.json')
    observed = File.join(directory, 'observed.json')
    File.write(source, report.to_json(include_graph: true))
    File.write(observed, '[]')

    feedback = ->(input) { Necropsy::FeedbackWorkflow.new(static_report: input, observed_artifact: observed).compare }
    plan = ->(input) { Necropsy::RemovalWorkflow.new(report_path: input, candidate: 'Sample#dead', root: root).plan }
    expect(feedback.call(path)).to eq(feedback.call(source))
    expect(plan.call(path)).to eq(plan.call(source))
  end

  it 'rejects interrupted or concatenated streams and malformed records, including unused types' do
    header, *rows, footer = records
    malformed = [
      [header], [header, *rows], [header, *rows.drop(1), footer], [header, header, footer], [header, footer, footer],
      [header, '{', *rows, footer], [header, 'null', *rows, footer],
      [header, rows.first.sub('"node"', '"unknown"'), *rows, footer],
      [header, rows.first.sub('ndjson.v1', 'ndjson.v2'), *rows.drop(1), footer],
      [header, JSON.generate(JSON.parse(rows.first).merge('record' => 'call_site', 'data' => [])), *rows, footer]
    ]

    malformed.each do |lines|
      write_stream(lines)
      expect { compare(path, path) }.to raise_error(Necropsy::Error, /base diff report.*NDJSON/i)
    end
  end

  it 'rejects missing resolutions and malformed resolution counters when the footer supplies counts' do
    footer = JSON.parse(records.last)
    counts = footer.dig('data', 'observation', 'call_site_resolutions', 'status_counts')
    expect(counts.values.sum).to be_positive

    write_stream(records.reject { |line| JSON.parse(line)['record'] == 'resolution' })
    expect { compare(path, path) }.to raise_error(Necropsy::Error, /NDJSON resolution/)

    counts['complete'] = counts.fetch('complete').to_s
    write_stream([*records[0...-1], JSON.generate(footer)])
    expect { compare(path, path) }.to raise_error(Necropsy::Error, /NDJSON resolution/)
  end

  it 'keeps ordinary JSON independent of graph schema references in nested data' do
    payload = JSON.parse(report.to_json(include_graph: true))
    payload['diagnostics'] = { 'source' => { 'schema' => 'necropsy.graph.ndjson.v1' } }
    File.write(path, JSON.generate(payload))

    expect(compare(path, path).dig('validation', 'comparable')).to be(true)
  end

  it 'applies the same graph validation to stream records' do
    node = JSON.parse(records[1])
    node['data'].delete('definition_id')
    write_stream([records.first, JSON.generate(node), *records.drop(2)])

    expect { compare(path, path) }.to raise_error(Necropsy::Error, /graph nodes require definition_id/)
  end
end
