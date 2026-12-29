# frozen_string_literal: true

RSpec.describe Necropsy::RemovalWorkflow, 'source validation' do
  let(:source) { "class Sample\n  def dead; :unused; end\nend\n" }
  let(:source_path) { File.join(@root, 'sample.rb') }
  let(:marker) { File.join(@root, 'verification-ran') }

  around do |example|
    Dir.mktmpdir do |root|
      @root = root
      example.run
    end
  end

  def workflow_for(source, finding: {}, snapshot: false)
    File.write(source_path, source)
    report = Necropsy.analyze(root: @root)
    node = report.graph.method_nodes.find { |method| method.name == 'dead' }
    report_path = File.join(@root, 'report.json')
    payload = { 'findings' => [{ 'node' => node.to_h, 'classification' => 'unreachable' }.merge(finding)] }
    payload['source_snapshot'] = report.source_snapshot if snapshot
    File.write(report_path, JSON.generate(payload))
    described_class.new(report_path: report_path, candidate: node.graph_id, root: @root)
  end

  ['module_function :dead', 'alias_method :copy, :dead', 'private :dead', 'undef dead', 'remove_method :dead'].each do |directive|
    it "rejects a new #{directive} in another file even without a report snapshot" do
      original = "module Sample\n  def dead = :unused\nend\n"
      workflow = workflow_for(original)
      File.write(File.join(@root, 'extra.rb'), "module Sample\n  #{directive}\nend\n")

      expect { workflow.patch_preview }.to raise_error(Necropsy::Error, /candidate source/)
      expect { workflow.verify([RbConfig.ruby, '-e', 'File.write(ARGV.first, "")', marker]) }
        .to raise_error(Necropsy::Error, /candidate source/)
      expect(File).not_to exist(marker)
      expect(File.read(source_path)).to eq(original)
    end
  end

  it 'allows unrelated visibility declarations at the same location in a different file' do
    workflow = workflow_for(source)
    File.write(File.join(@root, 'extra.rb'), <<~RUBY)
      class Other
        def dead = :other
        private :dead
      end
      class Sample
        def self.dead = :other
        private_class_method :dead
      end
    RUBY

    expect(workflow.patch_preview).to include('-  def dead; :unused; end')
  end

  it 'checks the analyzed snapshot for new callers before patching or running verification' do
    workflow = workflow_for(source, snapshot: true)
    expect(workflow.patch_preview).to include('-  def dead; :unused; end')
    expect(workflow.verify([RbConfig.ruby, '-e', 'exit 0'])).to include('passed' => true)
    File.write(File.join(@root, 'run.rb'), "Sample.new.dead\n")

    expect { workflow.patch_preview }.to raise_error(Necropsy::Error, /snapshot/)
    expect { workflow.verify([RbConfig.ruby, '-e', 'File.write(ARGV.first, "")', marker]) }
      .to raise_error(Necropsy::Error, /snapshot/)
    expect(File).not_to exist(marker)
  end

  it 'recognizes an empty redirected report file without ignoring other changed references' do
    File.write(File.join(@root, 'report.json'), '')
    template = File.join(@root, 'page.erb')
    File.write(template, 'old')
    workflow = workflow_for(source, snapshot: true)

    expect(workflow.patch_preview).to include('-  def dead; :unused; end')
    expect(workflow.verify([RbConfig.ruby, '-e', 'exit 0'])).to include('passed' => true)
    File.write(template, 'new')
    expect { workflow.patch_preview }.to raise_error(Necropsy::Error, /snapshot/)
  end

  it 'does not accept a snapshot that changed during analysis' do
    workflow_for(source, snapshot: true)
    path = File.join(@root, 'report.json')
    report = JSON.parse(File.read(path))
    report['source_snapshot']['verification']['status'] = 'mismatch'
    File.write(path, JSON.generate(report))
    workflow = described_class.new(report_path: path, candidate: 'Sample#dead', root: @root)

    expect { workflow.patch_preview }.to raise_error(Necropsy::Error, /snapshot/)
  end

  [{ 'classification' => 'blocked' }, { 'classification' => 'test_only_reachable' },
   { 'actionability' => 'diagnostic' }, { 'analysis_completeness' => 'partial' },
   { 'blockers' => [{ 'kind' => 'dynamic_dispatch' }] }].each do |finding|
    it "keeps plans available but rejects removal for #{finding.inspect}" do
      workflow = workflow_for(source, finding: finding)
      expect(workflow.plan).to include('candidate')
      expect { workflow.patch_preview }.to raise_error(Necropsy::Error, /review candidate/)
      expect { workflow.verify([RbConfig.ruby, '-e', 'File.write(ARGV.first, "")', marker]) }
        .to raise_error(Necropsy::Error, /review candidate/)
      expect(File).not_to exist(marker)
    end
  end

  {
    'a changed body' => ->(source) { source.sub(':unused', ':active') },
    'shifted lines' => ->(source) { source.sub('  def dead', "  def keep; end\n  def dead") },
    'a different owner' => ->(source) { source.sub('Sample', 'Other') },
    'a different visibility' => ->(source) { source.sub('def dead', 'private def dead') },
    'malformed Ruby' => ->(source) { source.delete_suffix("end\n") }
  }.each do |description, change|
    it "rejects #{description} before running verification" do
      workflow = workflow_for(source)
      updated_source = change.call(source)
      File.write(source_path, updated_source)

      expect { workflow.patch_preview }.to raise_error(Necropsy::Error, /candidate source/)
      expect { workflow.verify([RbConfig.ruby, '-e', 'File.write(ARGV.first, "")', marker]) }
        .to raise_error(Necropsy::Error, /candidate source/)
      expect(File).not_to exist(marker)
      expect(File.read(source_path)).to eq(updated_source)
    end
  end

  {
    'a shared first line' => "class Sample\n  def keep; end; def dead; end\nend\n",
    'a shared last line' => "class Sample\n  def dead\n    :unused\n  end; def keep; end\nend\n",
    'a heredoc past an endless definition' => "class Sample\n  def dead = <<~TEXT\n    :unused\n  TEXT\nend\n",
    'a combined accessor declaration' => "class Sample\n  attr_reader :dead, :keep\nend\n",
    'an alias declaration' => "class Sample\n  def keep; end\n  alias dead keep\nend\n",
    'a definition used as an argument' => "class Sample\n  configure(\n    def dead; end\n  )\nend\n",
    'a definition that evaluates an extra argument' => "class Sample\n  define_method(:dead, load_implementation)\nend\n"
  }.each do |description, unsafe_source|
    it "rejects #{description}" do
      expect { workflow_for(unsafe_source).patch_preview }.to raise_error(Necropsy::Error, /candidate source/)
    end
  end

  it 'rejects an identical definition shifted to a different ordinal at the same line' do
    workflow = workflow_for(source.sub('  def dead', "  # spacer\n  def dead"))
    File.write(source_path, source.sub('  def dead', "  def dead; :unused; end\n  def dead"))

    expect { workflow.patch_preview }.to raise_error(Necropsy::Error, /candidate source/)
  end

  ["def Target.dead = :unused\n", "class << Target\n  def dead = :unused\nend\n"].each do |declaration|
    it "rechecks a cross-file constant alias for #{declaration.lines.first.strip}" do
      provider = File.join(@root, 'provider.rb')
      File.write(provider, "class Host; end\nTarget = Host\n")
      workflow = workflow_for("require_relative 'provider'\n#{declaration}")
      expect(workflow.patch_preview).to match(/^-\s*def (?:Target\.)?dead = :unused$/)
      result = workflow.verify([RbConfig.ruby, '-e', 'load "sample.rb"; abort if Host.respond_to?(:dead)'])
      expect(result).to include('passed' => true, 'status' => 0)
      expect(File.read(source_path)).to include(declaration)

      File.write(provider, "class Other; end\nTarget = Other\n")
      expect { workflow.patch_preview }.to raise_error(Necropsy::Error, /no longer matches/)
      expect { workflow.verify([RbConfig.ruby, '-e', 'exit 0']) }.to raise_error(Necropsy::Error, /no longer matches/)
    end
  end

  it 'rejects a constant receiver that has become an alias since the report' do
    provider = File.join(@root, 'provider.rb')
    File.write(provider, "class Target; end\n")
    workflow = workflow_for("require_relative 'provider'\ndef Target.dead = :old\n")
    File.write(provider, "class Replacement; end\nTarget = Replacement\n")
    expect { workflow.patch_preview }.to raise_error(Necropsy::Error, /no longer matches/)
  end

  it 'removes a standalone literal singleton method declaration' do
    workflow = workflow_for("class Sample\n  define_singleton_method(:dead) { :unused }\nend\n")

    expect(workflow.patch_preview).to include("-  define_singleton_method(:dead) { :unused }\n")
  end

  it 'removes a visibility-wrapped definition as one statement' do
    workflow = workflow_for("class Sample\n  private def dead; end # unused\nend\n")

    expect(workflow.patch_preview).to include("-  private def dead; end # unused\n")
  end
end
