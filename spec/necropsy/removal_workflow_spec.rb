# frozen_string_literal: true

RSpec.describe Necropsy::RemovalWorkflow do
  it 'previews a physical method removal and verifies it in an isolated copy' do
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, 'lib'))
      source_path = File.join(root, 'lib/sample.rb')
      File.write(source_path, "class Sample\n  def dead\n    :dead\n  end\nend\n")
      report_path = File.join(root, 'report.json')
      File.write(report_path, JSON.generate(
                                'analysis_health' => { 'status' => 'complete' },
                                'findings' => [{
                                  'classification' => 'unreachable', 'actionability' => 'review_candidate', 'blockers' => [],
                                  'node' => {
                                    'definition_id' => 'def:dead', 'symbol_id' => 'Sample#dead', 'file' => 'lib/sample.rb',
                                    'line' => 2, 'end_line' => 4, 'visibility' => 'private'
                                  }
                                }]
                              ))

      workflow = described_class.new(report_path: report_path, candidate: 'def:dead', root: root)
      patch = workflow.patch_preview
      command = <<~RUBY
        print 'a' * 4093, 'éé'
        STDERR.write('b' * 8192)
        exit(!File.read('lib/sample.rb').include?('dead'))
      RUBY
      result = JSON.parse(JSON.generate(workflow.verify([RbConfig.ruby, '-e', command])))

      expect(patch).to include('--- a/lib/sample.rb', '-  def dead', '-  end')
      expect(result).to include('passed' => true, 'timed_out' => false, 'status' => 0,
                                'stdout' => "#{'a' * 4093}é", 'stderr' => 'b' * 4096)
      expect(File.read(source_path)).to include('def dead')
      expect(workflow.verify([RbConfig.ruby, '-e', 'exit 7'])).to include('passed' => false, 'timed_out' => false, 'status' => 7)
    end
  end

  it 'returns a failed bounded result when verification exceeds its timeout' do
    Dir.mktmpdir do |root|
      source_path = File.join(root, 'sample.rb')
      File.write(source_path, "class Sample\n  def dead\n    :dead\n  end\nend\n")
      report_path = File.join(root, 'report.json')
      File.write(report_path, JSON.generate(
                                'findings' => [{
                                  'classification' => 'unreachable', 'actionability' => 'review_candidate', 'blockers' => [],
                                  'node' => {
                                    'definition_id' => 'def:dead', 'symbol_id' => 'Sample#dead', 'file' => 'sample.rb',
                                    'line' => 2, 'end_line' => 4
                                  }
                                }]
                              ))

      workflow = described_class.new(report_path: report_path, candidate: 'def:dead', root: root,
                                     timeout_seconds: 0.05)
      result = workflow.verify([RbConfig.ruby, '-e', 'sleep 2'])

      expect(result).to include('passed' => false, 'timed_out' => true, 'status' => nil)

      allow(Timeout).to receive(:timeout).with(0.05) do |&wait_for_command|
        wait_for_command.call
        raise Timeout::Error
      end
      expect(workflow.verify([RbConfig.ruby, '-e', 'exit 7'])).to include('passed' => false, 'timed_out' => true, 'status' => nil)
    end
  end

  it 'rejects a non-mapping removal report' do
    Dir.mktmpdir do |root|
      report_path = File.join(root, 'report.yml')
      File.write(report_path, "- not-a-report\n")

      expect do
        described_class.new(report_path: report_path, candidate: 'def:dead', root: root)
      end.to raise_error(Necropsy::Error, /must contain a mapping/)
    end
  end

  it 'rejects a candidate source symlink without touching its target' do
    Dir.mktmpdir do |outside_directory|
      Dir.mktmpdir do |root|
        outside_path = File.join(outside_directory, 'victim.rb')
        File.write(outside_path, "class Victim\n  def dead\n    :secret\n  end\nend\n")
        File.symlink(outside_path, File.join(root, 'link.rb'))
        report_path = File.join(root, 'report.json')
        File.write(report_path, JSON.generate(
                                  'findings' => [{
                                    'node' => {
                                      'definition_id' => 'def:dead', 'symbol_id' => 'Victim#dead', 'file' => 'link.rb',
                                      'line' => 2, 'end_line' => 4
                                    }
                                  }]
                                ))
        before = File.read(outside_path)
        workflow = described_class.new(report_path: report_path, candidate: 'def:dead', root: root)

        expect { workflow.verify([RbConfig.ruby, '-e', 'exit 0']) }
          .to raise_error(Necropsy::Error, /symlink/)
        expect(File.read(outside_path)).to eq(before)
      end
    end
  end

  it 'does not report a malformed candidate as a timeout configuration error' do
    Dir.mktmpdir do |root|
      report_path = File.join(root, 'report.json')
      File.write(report_path, JSON.generate('findings' => [{ 'node' => [] }]))

      expect do
        described_class.new(report_path: report_path, candidate: 'def:dead', root: root)
      end.to raise_error(Necropsy::Error, /finding nodes must contain mappings/)
    end
  end
end
