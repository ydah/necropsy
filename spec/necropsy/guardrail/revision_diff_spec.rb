# frozen_string_literal: true

require 'open3'
require 'necropsy/cli'

RSpec.describe Necropsy::Guardrail::RevisionDiff do
  it 'compares two Git revisions without mutating the repository worktree' do
    Dir.mktmpdir do |root|
      write_project_file(root, '.necropsy.yml', { cache: { enabled: false } }.to_yaml)
      write_project_file(root, 'app/sample.rb', "class Sample\n  def live\n    :live\n  end\nend\n")
      base_revision = commit_project(root, 'initial')

      write_project_file(root, 'app/removed.rb', "class Removed\n  def dead\n    :dead\n  end\nend\n")
      head_revision = commit_project(root, 'add removed')
      before = Dir.children(root).sort
      analyzed = []
      allow(Necropsy).to receive(:analyze).and_wrap_original do |analyze, **options|
        expect(analyzed.select { |directory| File.exist?(directory) }).to be_empty
        analyzed << options.fetch(:root)
        analyze.call(**options)
      end

      result = described_class.compare(root: root, base_revision: base_revision, head_revision: head_revision)

      expect(result.dig('validation', 'comparable')).to be(true)
      expect(result.dig('base', 'name')).to eq('necropsy')
      expect(result.dig('head', 'name')).to eq('necropsy')
      expect(Dir.children(root).sort).to eq(before)
      expect(analyzed.size).to eq(2)
      expect(analyzed.select { |directory| File.exist?(directory) }).to be_empty
    end
  end

  it 'reads binary archive data from a file without buffering the repository in memory' do
    root = create_project(files: { 'app/example.rb' => "class Example\n  def run = 1\nend\n" })
    bytes = "\x00\xFF".b * 65_536
    File.binwrite(File.join(root, 'data.bin'), bytes)
    File.binwrite(File.join(root, 'empty.dat'), '')
    commit_project(root, 'binary')
    allow(Gem::Package::TarReader).to receive(:new).and_wrap_original do |reader, input|
      expect(input).to be_a(File)
      reader.call(input)
    end
    allow(Necropsy).to receive(:analyze).and_wrap_original do |analyze, **options|
      expect(File.binread(File.join(options.fetch(:root), 'data.bin'))).to eq(bytes)
      expect(File.size(File.join(options.fetch(:root), 'empty.dat'))).to be_zero
      analyze.call(**options)
    end

    expect(described_class.compare(root: root, base_revision: 'HEAD').dig('validation', 'comparable')).to be(true)
  end

  it 'uses Git extended paths for long filenames and deeply nested Ruby files' do
    root = create_project(files: {
                            "lib/#{'価格表' * 13}\ninfo.rb" => "class Price\n  def total = 2\nend\n",
                            "#{'lib/deep/' * 30}other.rb" => "class Offer\n  def price = 1\nend\n",
                            'lib/ordinary.rb' => "class Normal\n  def live = 3\nend\n"
                          })
    commit_project(root, 'long names')
    temporary = File.join(create_project, '一時')
    FileUtils.mkdir_p(temporary)
    allow(Dir).to receive(:tmpdir).and_return(temporary)

    result = described_class.compare(root: root, base_revision: 'HEAD')

    expect(result.fetch('public_surface_changed')).to eq('added' => [], 'removed' => [], 'visibility_changed' => [])
    expect(result.fetch('newly_unreachable')).to be_empty
  end

  it 'supports a revision base against the current worktree' do
    Dir.mktmpdir do |root|
      write_project_file(root, '.necropsy.yml', { cache: { enabled: false } }.to_yaml)
      write_project_file(root, 'app/sample.rb', "class Sample\n  def live\n    :live\n  end\nend\n")
      base_revision = commit_project(root, 'initial')
      write_project_file(root, 'app/current.rb', "class Current\n  def run\n    :run\n  end\nend\n")

      result = described_class.compare(root: root, base_revision: base_revision)

      expect(result.dig('validation', 'comparable')).to be(true)
      expect(result).to include('analysis_health_changed', 'public_surface_changed')

      status = nil
      expect do
        status = Necropsy::CLI.run(['diff', '--root', root, '--base', base_revision])
      end.to output(satisfy { |output| JSON.parse(output).dig('validation', 'comparable') == true }).to_stdout
      expect(status).to eq(0)
    end
  end

  it 'matches a full report diff without exporting either complete graph' do
    root = create_project(files: {
                            'lib/task.rb' => "class Task\n  def perform = 1\nend\n",
                            'bin/app.rb' => "require_relative '../lib/task'\nTask.new.perform\n"
                          })
    commit_project(root, 'active task')
    base = Necropsy.analyze(root: root).to_h(include_graph: true)
    File.write(File.join(root, 'bin/app.rb'), "require_relative '../lib/task'\nTask.new\n")
    head = Necropsy.analyze(root: root).to_h(include_graph: true)
    expected = Necropsy::Guardrail::Diff.new(base: base, head: head).compare
    expect(expected.fetch('newly_unreachable')).to contain_exactly(include('symbol_id' => 'Task#perform'))

    allow(Necropsy).to receive(:analyze).and_wrap_original do |analyze, **options|
      report = analyze.call(**options)
      expect(report.graph).not_to receive(:to_h)
      report
    end

    expect(described_class.compare(root: root, base_revision: 'HEAD')).to eq(expected)
  end

  it 'rejects symlinks in a Git revision before analysis' do
    Dir.mktmpdir do |root|
      Dir.mktmpdir do |outside|
        write_project_file(root, '.necropsy.yml', { cache: { enabled: false } }.to_yaml)
        write_project_file(outside, 'outside.rb', "class Outside; end\n")
        File.symlink(File.join(outside, 'outside.rb'), File.join(root, 'linked.rb'))
        revision = commit_project(root, 'symlink')

        expect do
          described_class.compare(root: root, base_revision: revision)
        end.to raise_error(Necropsy::Error, /unsupported symlink/)
      end
    end
  end

  it 'does not pass option-like revision input to Git archive' do
    Dir.mktmpdir do |root|
      git_run(root, 'init', '-q')

      expect do
        described_class.compare(root: root, base_revision: '--output=/tmp/unsafe')
      end.to raise_error(Necropsy::Error, /Could not resolve Git revision/)
    end
  end

  def commit_project(root, message)
    git_run(root, 'init', '-q') unless File.directory?(File.join(root, '.git'))
    git_run(root, 'add', '.')
    git_run(root, '-c', 'user.name=Necropsy Test', '-c', 'user.email=necropsy@example.test', 'commit', '-qm', message)
    git_run(root, 'rev-parse', 'HEAD').strip
  end

  def git_run(root, *arguments)
    stdout, stderr, status = Open3.capture3('git', '-C', root, *arguments)
    raise "git failed: #{stderr}" unless status.success?

    stdout
  end
end
