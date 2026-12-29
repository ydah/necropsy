# frozen_string_literal: true

RSpec.describe Necropsy::ReferenceBarrier do
  it 'distinguishes quoted markers from trailing comments after multibyte text' do
    files = {
      'lib/job.rb' => 'class Job; def send_digest; end; def send_later; end; def skipped; end; end',
      'config/jobs.yml' => "label: \"注文 # send_digest\" # skipped\n",
      'config/job.js' => "const label = '🌿 // sendLater'; // skipped\n"
    }

    with_project(files: files, config: { cache: { enabled: false } }) do |root|
      findings = Necropsy.analyze(root: root).findings.to_h { |finding| [finding.node.name, finding.classification] }
      expect(findings).to eq('send_digest' => :blocked, 'send_later' => :blocked, 'skipped' => :unreachable)
    end
  end

  it 'counts empty files and continues looking for references' do
    files = {
      'lib/target.rb' => 'class Target; def send_digest; end; end',
      'config/empty.txt' => '',
      'config/jobs.yml' => "handler: send_digest\n"
    }

    with_project(files: files, config: { cache: { enabled: false } }) do |root|
      report = Necropsy.analyze(root: root)
      expect(report.findings).to include(have_attributes(classification: :blocked))
      expect(report.diagnostics.fetch('non_ruby_reference_barrier')).to include(
        'files_scanned' => 2, 'matches' => 1, 'bytes_scanned' => files.fetch('config/jobs.yml').bytesize
      )
    end
  end

  it 'blocks candidate definitions referenced by ERB, YAML, GraphQL, and scheduler text' do
    files = {
      'lib/barrier_target.rb' => <<~RUBY,
        class BarrierTarget
          def widget_title; end
          def send_digest; end
          def account_status; end
          def perform_cleanup; end
          def cli_dispatch; end
          def truly_dead; end

          private :widget_title
        end
      RUBY
      'app/views/widgets/index.html.erb' => '<%= widget_title %>',
      'config/jobs.yml' => "handler: send_digest\n",
      'schema/api.graphql' => "accountStatus: String\n",
      'config/schedule.conf' => "nightly = BarrierTarget#perform_cleanup\n",
      'config/command.conf' => "command = bundle exec job --handler cli_dispatch\n"
    }
    config = { cache: { enabled: false }, paths: { analyze: ['lib/**'], reference: ['**/*'] } }

    with_project(files: files, config: config) do |root|
      report = Necropsy::Runner.new(root: root).analyze
      findings = report.findings.to_h { |finding| [finding.node.name, finding] }

      %w[widget_title send_digest account_status perform_cleanup cli_dispatch].each do |name|
        expect(findings.fetch(name)).to have_attributes(classification: :blocked, confidence: :low)
        expect(findings.fetch(name).blockers).to include(
          have_attributes(kind: :unparsed_external_reference, scope_kind: :definition)
        )
      end
      expect(findings.fetch('truly_dead')).to have_attributes(classification: :unreachable)
      expect(report.diagnostics.fetch('non_ruby_reference_barrier')).to include(
        'scanner' => 'portable_ruby',
        'matched_definitions' => 5,
        'matches' => 5
      )

      explanation = Necropsy::Diagnostics.new(report).explain('BarrierTarget#widget_title')
      blocker = explanation.fetch('blockers').find { |entry| entry['kind'] == 'unparsed_external_reference' }
      expect(blocker.fetch('metadata')).to include(
        'file' => 'app/views/widgets/index.html.erb',
        'line' => 1,
        'snippet' => '<%= widget_title %>',
        'match_kind' => 'method_name'
      )
      expect(Necropsy::Diagnostics.new(report).render(explanation)).to include(
        'Match: <%= widget_title %>'
      )
    end
  end

  ['private def widget_title = format_title', "def widget_title = format_title\n  private :widget_title"].each do |declaration|
    it "keeps private helpers of a possible template entry point for #{declaration.inspect}" do
      files = {
        'lib/widget.rb' => <<~RUBY,
          class Widget
            #{declaration}
            private def format_title = normalize_title
            private def normalize_title = 'title'
            private def unused = 1
          end
        RUBY
        'app/views/layout.html.erb' => '<%= widget_title %>'
      }
      with_project(files: files) do |root|
        report = Necropsy.analyze(root: root)
        findings = report.findings.to_h { |finding| [finding.node.name, finding] }

        %w[format_title normalize_title].each do |name|
          finding = findings.fetch(name)
          expect(finding.blockers).to include(have_attributes(
                                                kind: :uncertain_caller,
                                                metadata: include('file' => 'app/views/layout.html.erb', 'line' => 1)
                                              ))
          expect(report.reachability.runtime_paths).not_to have_key(finding.node.graph_id)
        end
        expect(findings.fetch('unused')).to be_actionable
        expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      end
    end
  end

  [
    'Job.public_method_defined?(:job_run)',
    'class Other; def check(job) = job.job_run; end',
    'class Job; def job_run = second_step; private def second_step = :ok; end'
  ].each do |declaration|
    it "checks scheduler references even when #{declaration} already protects the entry point" do
      files = {
        'lib/job.rb' => "class Job; def job_run = execute_step; private def execute_step = :ok; end\n#{declaration}",
        'bin/start.rb' => "require_relative '../lib/job'",
        'config/jobs.yml' => "handler: job_run\n"
      }
      with_project(files: files) do |root|
        report = Necropsy.analyze(root: root)
        jobs = report.findings.select { |finding| finding.node.symbol_id == 'Job#job_run' }
        helpers = report.findings.select { |finding| finding.node.name.end_with?('_step') }

        expect(jobs).not_to be_empty
        expect(jobs.map(&:blockers)).to all(include(have_attributes(kind: :unparsed_external_reference)))
        expect(helpers.size).to eq(jobs.size)
        expect(helpers.map(&:blockers)).to all(include(have_attributes(kind: :uncertain_caller)))
        expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      end
    end
  end

  it 'protects analyzed helpers of a scheduler entry defined in the reference scope' do
    files = {
      'lib/actions.rb' => 'class Job; private def execute_step = 1; private def unused = 2; end',
      'app/job.rb' => 'class Job; def job_run = execute_step; end',
      'config/jobs.yml' => "handler: job_run\n"
    }
    with_project(files: files, config: { paths: { analyze: ['lib/**'], reference: ['**/*'] } }) do |root|
      report = Necropsy.analyze(root: root)
      findings = report.findings.to_h { |finding| [finding.node.name, finding] }

      expect(findings.keys).to contain_exactly('execute_step', 'unused')
      expect(findings.fetch('execute_step').blockers).to include(have_attributes(kind: :uncertain_caller))
      expect(findings.fetch('unused')).to be_actionable
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
    end
  end

  it 'requires strong context for common short method names' do
    files = {
      'lib/common_target.rb' => <<~RUBY,
        class CommonTarget
          def call; end
          def run; end
        end
      RUBY
      'README.txt' => "call this command to run the example.\n",
      'README.md' => "# run\n",
      'config/handler.yml' => "handler: :call\n"
    }
    config = { cache: { enabled: false }, paths: { analyze: ['lib/**'], reference: ['**/*'] } }

    with_project(files: files, config: config) do |root|
      findings = Necropsy::Runner.new(root: root).analyze.findings.to_h do |finding|
        [finding.node.name, finding]
      end

      expect(findings.fetch('call')).to have_attributes(classification: :blocked)
      expect(findings.fetch('call').blockers.map(&:metadata)).to include(
        include('match_kind' => 'symbol_or_string')
      )
      expect(findings.fetch('call').blockers.map(&:metadata)).not_to include(include('file' => 'README.txt'))
      expect(findings.fetch('run')).to have_attributes(classification: :unreachable)
    end
  end

  it 'searches only executable Ruby regions of ERB templates' do
    files = {
      'lib/erb_target.rb' => <<~RUBY,
        class ErbTarget
          def html_display_only; end
          def ruby_reference; end
        end
      RUBY
      'app/views/widgets/show.html.erb' => <<~ERB
        <p>html_display_only</p>
        <%= ruby_reference %>
      ERB
    }
    config = { cache: { enabled: false }, paths: { analyze: ['lib/**'], reference: ['**/*'] } }

    with_project(files: files, config: config) do |root|
      findings = Necropsy::Runner.new(root: root).analyze.findings.to_h { |finding| [finding.node.name, finding] }

      expect(findings.fetch('html_display_only')).to have_attributes(classification: :unreachable)
      expect(findings.fetch('ruby_reference')).to have_attributes(classification: :blocked)
      expect(findings.fetch('ruby_reference').blockers.first.metadata).to include(
        'file' => 'app/views/widgets/show.html.erb', 'line' => 2
      )
    end
  end

  it 'matches common names in adjacent ERB tags and Ruby inside HTML comments' do
    files = {
      'lib/erb_target.rb' => <<~RUBY,
        class ErbTarget
          def show; end
          def update; end
          def html_comment_only; end
        end
      RUBY
      'views/example.erb' => '<!-- html_comment_only <%=show%><%=update%> -->'
    }
    config = { cache: { enabled: false }, paths: { analyze: ['lib/**'], reference: ['**/*'] } }

    with_project(files: files, config: config) do |root|
      findings = Necropsy::Runner.new(root: root).analyze.findings.to_h { |finding| [finding.node.name, finding] }

      %w[show update].each do |name|
        expect(findings.fetch(name)).to have_attributes(classification: :blocked)
        expect(findings.fetch(name).blockers.first.metadata).to include(
          'file' => 'views/example.erb', 'line' => 1, 'snippet' => files.fetch('views/example.erb'),
          'match_kind' => 'structured_reference'
        )
      end
      expect(findings.fetch('html_comment_only')).to have_attributes(classification: :unreachable)
    end
  end

  it 'finds multiline ERB calls and skips comments when streaming large templates' do
    stub_const('Necropsy::ReferenceBarrier::MAX_FILE_BYTES', 16)
    template = <<~ERB
      #{"<p>irrelevant markup</p>\n" * 10}<%=
        streamed_call
      %>
      <%#
        commented_call
      %>
    ERB
    files = {
      'lib/stream_target.rb' => 'class StreamTarget; def streamed_call; end; def commented_call; end; end',
      'views/streamed.erb' => template
    }
    config = { cache: { enabled: false }, paths: { analyze: ['lib/**'], reference: ['**/*'] } }

    with_project(files: files, config: config) do |root|
      report = Necropsy::Runner.new(root: root).analyze
      findings = report.findings.to_h { |finding| [finding.node.name, finding] }

      expect(findings.fetch('streamed_call')).to have_attributes(classification: :blocked)
      expect(findings.fetch('streamed_call').blockers.first.metadata).to include(
        'file' => 'views/streamed.erb', 'line' => 12, 'snippet' => 'streamed_call'
      )
      expect(findings.fetch('commented_call')).to have_attributes(classification: :unreachable)
      expect(report.diagnostics.dig('non_ruby_reference_barrier', 'files_streamed')).to eq(1)
    end
  end

  it 'fails closed when a streamed ERB tag exceeds the buffer limit' do
    stub_const('Necropsy::ReferenceBarrier::MAX_FILE_BYTES', 128)
    stub_const('Necropsy::ReferenceBarrier::MAX_TEMPLATE_CHUNK_BYTES', 128)
    files = {
      'lib/stream_target.rb' => 'class StreamTarget; def streamed_call; end; end',
      'views/streamed.erb' => "<%=\n#{'  # padding' * 12}\n  streamed_call\n%>"
    }
    config = { cache: { enabled: false }, paths: { analyze: ['lib/**'], reference: ['**/*'] } }

    with_project(files: files, config: config) do |root|
      report = Necropsy::Runner.new(root: root).analyze

      expect(report.analysis_health).to have_attributes(status: :degraded)
      expect(report.diagnostics.dig('non_ruby_reference_barrier', 'skipped_counts')).to include('oversized' => 1)
    end
  end

  it 'ignores comments and Ruby references but blocks conclusions when generated references are skipped' do
    files = {
      'lib/ignored_target.rb' => <<~RUBY,
        class IgnoredTarget
          def comment_only; end
          def erb_comment_only; end
          def erb_multiline_comment_only; end
          def generated_only; end
          def ruby_literal_only; end
        end
      RUBY
      'config/comment.yml' => "# comment_only\nkey: value # comment_only\n",
      'app/views/comment.erb' => "<% # erb_comment_only %>\n<%\n# erb_multiline_comment_only\n%>\n",
      'config/generated/api.yml' => "# This file is automatically generated. DO NOT EDIT.\ngenerated_only\n",
      'config/handwritten.yml' => "description: generated file settings\nhandler: generated_only\n",
      'scripts/reference.rb' => "REFERENCE = 'ruby_literal_only'\n"
    }
    config = { cache: { enabled: false }, paths: { analyze: ['lib/**'], reference: ['**/*'] } }

    with_project(files: files, config: config) do |root|
      report = Necropsy::Runner.new(root: root).analyze
      findings = report.findings.select { |finding| finding.node.owner == 'IgnoredTarget' }

      expect(findings.map(&:classification)).to all(eq(:blocked))
      expect(report.analysis_health).to have_attributes(status: :degraded)
      expect(report.analysis_health.reasons).to include(include('code' => 'reference_scan_incomplete'))
      expect(report.diagnostics.dig('non_ruby_reference_barrier', 'skipped_counts')).to include(
        'generated' => 1
      )
    end
  end

  it 'streams large text files while bounding binary processing' do
    huge = "huge_marker\n#{'x' * (described_class::MAX_FILE_BYTES + 1)}"
    files = {
      'lib/limit_target.rb' => <<~RUBY,
        class LimitTarget
          def binary_marker; end
          def huge_marker; end
        end
      RUBY
      'data/payload.dat' => "binary_marker\0payload",
      'data/huge.txt' => huge
    }
    config = { cache: { enabled: false }, paths: { analyze: ['lib/**'], reference: ['**/*'] } }

    with_project(files: files, config: config) do |root|
      report = Necropsy::Runner.new(root: root).analyze
      findings = report.findings.select { |finding| finding.node.owner == 'LimitTarget' }

      expect(findings.find { |finding| finding.node.name == 'binary_marker' }).to have_attributes(
        classification: :unreachable
      )
      expect(findings.find { |finding| finding.node.name == 'huge_marker' }).to have_attributes(
        classification: :blocked
      )
      expect(report.analysis_health).to have_attributes(status: :complete)
      expect(report.diagnostics.dig('non_ruby_reference_barrier', 'skipped_counts')).to include(
        'binary' => 1
      )
      expect(report.diagnostics.dig('non_ruby_reference_barrier', 'skipped_samples')).to include(
        { 'file' => 'data/payload.dat', 'reason' => 'binary' }
      )
      expect(report.diagnostics.dig('non_ruby_reference_barrier', 'files_streamed')).to eq(1)
      expect(findings.find { |finding| finding.node.name == 'huge_marker' }.blockers).to include(
        have_attributes(kind: :unparsed_external_reference)
      )
    end
  end

  it 'fails closed when the aggregate reference scan byte budget is exhausted' do
    stub_const('Necropsy::ReferenceBarrier::MAX_TOTAL_SCAN_BYTES', 8)
    files = {
      'lib/budget_target.rb' => 'class BudgetTarget; private; def hidden_reference; end; end',
      'config/reference.txt' => "hidden_reference\n"
    }
    config = { cache: { enabled: false }, paths: { analyze: ['lib/**'], reference: ['**/*'] } }

    with_project(files: files, config: config) do |root|
      report = Necropsy::Runner.new(root: root).analyze
      finding = report.findings.find { |candidate| candidate.node.name == 'hidden_reference' }

      expect(finding).to have_attributes(classification: :blocked)
      expect(report.analysis_health).to have_attributes(status: :degraded)
      expect(report.analysis_health.reasons).to include(include('code' => 'reference_scan_incomplete'))
      expect(finding.blockers).to include(have_attributes(kind: :reference_scan_incomplete))
      expect(report.diagnostics.dig('non_ruby_reference_barrier', 'skipped_counts')).to include('scan_budget' => 1)
    end
  end

  it 'fails closed when the aggregate reference scan time budget is exhausted' do
    stub_const('Necropsy::ReferenceBarrier::MAX_SCAN_SECONDS', 0.0)
    files = {
      'lib/time_target.rb' => 'class TimeTarget; def hidden_reference; end; end',
      'config/reference.txt' => "hidden_reference\n"
    }
    config = { cache: { enabled: false }, paths: { analyze: ['lib/**'], reference: ['**/*'] } }

    with_project(files: files, config: config) do |root|
      report = Necropsy::Runner.new(root: root).analyze
      finding = report.findings.find { |candidate| candidate.node.name == 'hidden_reference' }

      expect(finding).to have_attributes(classification: :blocked)
      expect(report.analysis_health).to have_attributes(status: :degraded)
      expect(report.diagnostics.dig('non_ruby_reference_barrier', 'skipped_counts')).to include('time_budget' => 1)
      expect(report.diagnostics.dig('non_ruby_reference_barrier', 'time_budget_exceeded')).to be(true)
    end
  end

  it 'bounds stored matches per physical definition' do
    references = 8.times.map { |index| "item#{index}: bounded_reference" }.join("\n")
    files = {
      'lib/bounded_target.rb' => 'class BoundedTarget; def bounded_reference; end; end',
      'config/references.yml' => references
    }
    config = { cache: { enabled: false }, paths: { analyze: ['lib/**'], reference: ['**/*'] } }

    with_project(files: files, config: config) do |root|
      report = Necropsy::Runner.new(root: root).analyze
      finding = report.findings.find { |candidate| candidate.node.name == 'bounded_reference' }

      expect(finding.blockers.length).to eq(described_class::MAX_MATCHES_PER_DEFINITION)
      expect(report.diagnostics.dig('non_ruby_reference_barrier', 'truncated_matches')).to eq(3)
      human = Necropsy::Reporter.new(report).render(min_confidence: :low)
      expect(human).to include('match item0: bounded_reference')
    end
  end

  it 'retains runtime evidence when test fixtures could fill the per-definition match limit' do
    files = {
      'lib/target.rb' => 'class Target; def shared_reference; end; end',
      'spec/fixtures/references.txt' => "shared_reference\n" * described_class::MAX_MATCHES_PER_DEFINITION,
      'templates/reference.txt' => "shared_reference\n"
    }
    config = { cache: { enabled: false } }

    with_project(files: files, config: config) do |root|
      finding = Necropsy::Runner.new(root: root).analyze.findings.find do |candidate|
        candidate.node.name == 'shared_reference'
      end

      expect(finding).to have_attributes(classification: :blocked)
      expect(finding.blockers.map(&:metadata)).to include(include('file' => 'templates/reference.txt'))
    end
  end

  it 'searches runtime evidence before test fixtures can exhaust the total match budget' do
    stub_const('Necropsy::ReferenceBarrier::MAX_TOTAL_MATCHES', 1)
    files = {
      'lib/target.rb' => 'class Target; def fixture_reference; end; def runtime_reference; end; end',
      'spec/fixtures/references.txt' => "fixture_reference\nfixture_reference\n",
      'templates/reference.txt' => "runtime_reference\n"
    }
    config = { cache: { enabled: false } }

    with_project(files: files, config: config) do |root|
      report = Necropsy::Runner.new(root: root).analyze
      findings = report.findings.to_h { |finding| [finding.node.name, finding] }

      expect(findings.fetch('runtime_reference')).to have_attributes(classification: :blocked)
      expect(findings.fetch('fixture_reference')).to have_attributes(classification: :unreachable)
      expect(report.analysis_health).to have_attributes(status: :complete)
      expect(report.diagnostics.dig('non_ruby_reference_barrier', 'skipped_counts')).to include('match_budget' => 1)
    end
  end

  it 'searches runtime evidence before the scan deadline can expire in test fixtures' do
    now = 0.0
    allow(described_class).to receive(:new).and_wrap_original do |constructor, **options|
      constructor.call(**options, monotonic_clock: -> { now })
    end
    files = {
      'lib/target.rb' => 'class Target; def runtime_reference; end; end',
      'spec/fixtures/references.txt' => "fixture_reference\n",
      'templates/reference.txt' => "runtime_reference\n"
    }

    with_project(files: files, config: { cache: { enabled: false } }) do |root|
      allow(File).to receive(:binread).and_call_original
      fixture = File.join(root, 'spec/fixtures/references.txt')
      allow(File).to receive(:binread).with(fixture, described_class::MAX_FILE_BYTES + 1)
                                      .and_wrap_original do |read, *args|
        now = described_class::MAX_SCAN_SECONDS + 1
        read.call(*args)
      end

      report = Necropsy::Runner.new(root: root).analyze
      finding = report.findings.find { |candidate| candidate.node.name == 'runtime_reference' }

      expect(finding).to have_attributes(classification: :blocked)
      expect(report.analysis_health).to have_attributes(status: :complete)
      expect(report.diagnostics.dig('non_ruby_reference_barrier', 'time_budget_exceeded')).to be(true)
    end
  end

  it 'keeps tool metadata and test-only text references out of runtime blockers' do
    files = {
      'lib/domain_target.rb' => <<~RUBY,
        class DomainTarget
          def labeled_dead; end
          private def fixture_only = fixture_helper
          private def fixture_helper = :ok
        end
      RUBY
      'gold.yml' => <<~YAML,
        dead_methods:
          - id: DomainTarget#labeled_dead
            classification: unreachable
      YAML
      'spec/fixtures/template.erb' => '<%= fixture_only %>'
    }
    config = {
      cache: { enabled: false },
      ci: { baseline: 'gold.yml' },
      paths: { analyze: ['lib/**'], reference: ['**/*'] }
    }

    with_project(files: files, config: config) do |root|
      report = Necropsy::Runner.new(root: root).analyze
      findings = report.findings.to_h { |finding| [finding.node.name, finding] }

      expect(findings.fetch('labeled_dead')).to have_attributes(classification: :unreachable)
      expect(findings.fetch('fixture_only')).to have_attributes(classification: :unreachable)
      expect(findings.fetch('fixture_helper')).to be_actionable
      expect(report.graph.matching_blockers(findings.fetch('fixture_only').node, caller_domain: :test)).to include(
        have_attributes(kind: :unparsed_external_reference, caller_domain: :test)
      )
      expect(report.diagnostics.dig('non_ruby_reference_barrier', 'skipped_counts')).to include(
        'tool_metadata' => 2
      )
    end
  end

  it 'excludes only explicitly supplied benchmark metadata paths' do
    files = {
      'lib/benchmark_target.rb' => 'class BenchmarkTarget; def measured_candidate; end; end',
      'bench/reviewed_labels.yml' => "dead_methods:\n  - BenchmarkTarget#measured_candidate\n"
    }
    config = { cache: { enabled: false }, paths: { analyze: ['lib/**'], reference: ['**/*'] } }

    with_project(files: files, config: config) do |root|
      ordinary = Necropsy::Runner.new(root: root).analyze
      ignored = Necropsy::Runner.new(
        root: root,
        ignored_reference_paths: ['bench/reviewed_labels.yml']
      ).analyze

      ordinary_finding = ordinary.findings.find { |finding| finding.node.name == 'measured_candidate' }
      ignored_finding = ignored.findings.find { |finding| finding.node.name == 'measured_candidate' }
      expect(ordinary_finding).to have_attributes(classification: :blocked)
      expect(ignored_finding).to have_attributes(classification: :unreachable)
      expect(ignored.diagnostics.dig('non_ruby_reference_barrier', 'skipped_counts')).to include(
        'tool_metadata' => 2
      )
    end
  end

  it 'recognizes explicit string references to operator methods' do
    files = {
      'lib/operator_target.rb' => 'class OperatorTarget; def <=>(other) = 0; end',
      'config/comparator.yml' => "method: \"<=>\"\n"
    }
    config = { cache: { enabled: false }, paths: { analyze: ['lib/**'], reference: ['**/*'] } }

    with_project(files: files, config: config) do |root|
      finding = Necropsy::Runner.new(root: root).analyze.findings.find do |candidate|
        candidate.node.name == '<=>'
      end

      expect(finding).to have_attributes(classification: :blocked)
      expect(finding.blockers.first.metadata).to include(
        'file' => 'config/comparator.yml',
        'match_kind' => 'symbol_or_string',
        'matched_text' => '<=>'
      )
    end
  end

  it 'recognizes bare Unicode and operator method names' do
    files = {
      'lib/non_ascii_target.rb' => <<~RUBY,
        class NonAsciiTarget
          def 取得; end
          def []; end
        end
      RUBY
      'app/views/value.erb' => '<%= 取得 %>',
      'config/operator.yml' => "operator [] enabled\n"
    }
    config = { cache: { enabled: false }, paths: { analyze: ['lib/**'], reference: ['**/*'] } }

    with_project(files: files, config: config) do |root|
      findings = Necropsy::Runner.new(root: root).analyze.findings.to_h do |finding|
        [finding.node.name, finding]
      end

      expect(findings.fetch('取得')).to have_attributes(classification: :blocked)
      expect(findings.fetch('取得').blockers.first.metadata).to include(
        'file' => 'app/views/value.erb', 'match_kind' => 'method_name'
      )
      expect(findings.fetch('[]')).to have_attributes(classification: :blocked)
      expect(findings.fetch('[]').blockers.first.metadata).to include(
        'file' => 'config/operator.yml', 'match_kind' => 'method_name'
      )
    end
  end

  it 'indexes a large set of non-token candidates before scanning text lines' do
    definitions = 200.times.map { |index| "def 操作_#{index}; end" }.join("\n")
    unrelated_lines = "ordinary text\n" * 2_000
    files = {
      'lib/indexed_target.rb' => "class IndexedTarget\n#{definitions}\nend\n",
      'config/indexed.txt' => "#{unrelated_lines}handler = 操作_137\n"
    }
    config = { cache: { enabled: false }, paths: { analyze: ['lib/**'], reference: ['**/*'] } }

    with_project(files: files, config: config) do |root|
      findings = Necropsy::Runner.new(root: root).analyze.findings.to_h do |finding|
        [finding.node.name, finding]
      end

      expect(findings.fetch('操作_137')).to have_attributes(classification: :blocked)
      expect(findings.fetch('操作_0')).to have_attributes(classification: :unreachable)
    end
  end

  it 'uses qualified owners to narrow same-name definitions' do
    files = {
      'lib/qualified_targets.rb' => <<~RUBY,
        class QualifiedFoo
          def qualified_only; end
          def also_bare; end
        end
        class QualifiedBar
          def qualified_only; end
          def also_bare; end
        end
      RUBY
      'config/qualified.conf' => "target = QualifiedFoo#qualified_only\n",
      'config/mixed.conf' => "target = QualifiedFoo#also_bare fallback also_bare\n"
    }
    config = { cache: { enabled: false }, paths: { analyze: ['lib/**'], reference: ['**/*'] } }

    with_project(files: files, config: config) do |root|
      findings = Necropsy::Runner.new(root: root).analyze.findings.to_h do |finding|
        [finding.node.symbol_id, finding]
      end

      expect(findings.fetch('QualifiedFoo#qualified_only')).to have_attributes(classification: :blocked)
      expect(findings.fetch('QualifiedBar#qualified_only')).to have_attributes(classification: :unreachable)
      expect(findings.fetch('QualifiedFoo#also_bare')).to have_attributes(classification: :blocked)
      expect(findings.fetch('QualifiedBar#also_bare')).to have_attributes(classification: :blocked)
    end
  end

  it 'skips the name index in Ruby-only projects' do
    with_project(files: { 'lib/job.rb' => 'class Job; def send_digest; end; end' }) do |root|
      graph = graph_for_project(root)
      barrier = described_class.new(graph: graph, project: project_for(root))
      expect(barrier).not_to receive(:lower_camel_case)

      expect(barrier.apply(graph.method_nodes)).to eq(0)
      expect(graph.observation.fetch('non_ruby_reference_barrier')).to include(
        'candidate_definitions' => 1, 'files_considered' => 0, 'matches' => 0
      )
    end
  end

  it 'checks the owners once per spelling and line across colliding names' do
    files = {
      'lib/targets.rb' => <<~RUBY,
        class First
          def send_digest; end
          def 登録; end
        end
        class Second
          def sendDigest; end
          def 登録; end
        end
      RUBY
      'config/tasks.yml' => "run: First#sendDigest sendDigest\nhandler: Second#登録\n"
    }
    with_project(files: files) do |root|
      graph = graph_for_project(root)
      barrier = described_class.new(graph: graph, project: project_for(root))
      allow(barrier).to receive(:qualified_pattern).and_call_original

      expect(barrier.apply(graph.method_nodes)).to eq(3)
      expect(barrier).to have_received(:qualified_pattern).twice
      matches = graph.blockers.select { |b| b.kind == :unparsed_external_reference }
      expect(matches.map { |b| b.metadata.values_at('symbol_id', 'match_kind') }).to contain_exactly(
        %w[First#send_digest qualified_owner], %w[Second#sendDigest method_name], %w[Second#登録 qualified_owner]
      )
    end
  end
end
