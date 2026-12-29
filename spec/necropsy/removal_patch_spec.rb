# frozen_string_literal: true

require 'necropsy/cli'

RSpec.describe Necropsy::RemovalWorkflow, '#patch_preview' do
  let(:source_path) { File.join(@root, 'with space.rb') }
  let(:node) { Necropsy.analyze(root: @root).graph.method_nodes.find { |method| method.name == 'dead' } }
  let(:report_path) do
    path = File.join(@root, 'report.json')
    File.write(path, JSON.generate('findings' => [{ 'node' => node.to_h, 'classification' => 'unreachable' }]))
    path
  end
  let(:workflow) { described_class.new(report_path: report_path, candidate: node.graph_id, root: @root) }

  around do |example|
    Dir.mktmpdir do |root|
      @root = root
      example.run
    end
  end

  {
    'context without a final newline' => ["class Sample\n  def dead; end\nend", "class Sample\nend"],
    'a removed method without a final newline' => ["class Sample; end\ndef Sample.dead; end", "class Sample; end\n"],
    'the only line of a file' => ["def Sample.dead; end\n", ''],
    'CRLF line endings' => ["class Sample\r\n  def dead; end\r\nend\r\n", "class Sample\r\nend\r\n"]
  }.each do |description, (source, expected)|
    it "applies outside a Git repository with #{description}" do
      File.binwrite(source_path, source)
      patch = workflow.patch_preview
      expect(File.binread(source_path)).to eq(source.b)

      _stdout, stderr, status = Open3.capture3('git', 'apply', '--check', '-', stdin_data: patch, chdir: @root)
      expect(status).to be_success, stderr
      _stdout, stderr, status = Open3.capture3('git', 'apply', '-', stdin_data: patch, chdir: @root)
      expect(status).to be_success, stderr
      expect(File.binread(source_path)).to eq(expected.b)
    end
  end

  [nil, 'config/analysis.yml'].each do |config_path|
    it "rechecks constants in the same paths as #{config_path || 'the default project config'}" do
      write_project_file(@root, config_path || '.necropsy.yml', "paths: { analyze: [lib], reference: [lib] }\n")
      write_project_file(@root, 'lib/host.rb', "class Target; end\n")
      write_project_file(@root, 'lib/run.rb', "require_relative 'host'\ndef Target.dead = :unused\n")
      write_project_file(@root, 'spec/fake_spec.rb', "class Other; end\nTarget = Other\n")
      report = Necropsy.analyze(root: @root, config_path: config_path)
      candidate = report.graph.nodes.fetch('Target.dead')
      path = File.join(@root, 'analysis.json')
      File.write(path, JSON.generate('findings' => report.findings.map(&:to_h)))
      command = ['patch', '--root', @root, '--report', path, '--candidate', candidate.graph_id]
      command.push('--config', config_path) if config_path

      expect { expect(Necropsy::CLI.run(command)).to eq(0) }.to output(/^-def Target.dead = :unused$/).to_stdout
    end
  end

  it 'prints and saves the same bytes as the preview' do
    File.binwrite(source_path, "class Sample; end\ndef Sample.dead; end")
    preview = workflow.patch_preview
    command = ['patch', '--root', @root, '--report', report_path, '--candidate', node.graph_id]
    expect { expect(Necropsy::CLI.run(command.dup)).to eq(0) }.to output(preview).to_stdout
    expect do
      expect(Necropsy::CLI.run(command + ['--output', 'removal.patch'])).to eq(0)
    end.to output(/Wrote /).to_stdout
    expect(File.binread(File.join(@root, 'removal.patch'))).to eq(preview.b)
  end
end
