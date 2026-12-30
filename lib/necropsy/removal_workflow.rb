# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'
require 'timeout'
require 'necropsy'
require_relative 'artifact_loader'

module Necropsy
  class RemovalWorkflow
    PROOF_OBLIGATIONS = %w[source load dispatch framework external_contract dynamic_evidence].freeze
    OUTPUT_LIMIT = 4_096
    DEFAULT_TIMEOUT_SECONDS = 300

    def initialize(report_path:, candidate:, root:, config_path: nil, timeout_seconds: DEFAULT_TIMEOUT_SECONDS)
      @report = ArtifactLoader.load_mapping(report_path, label: 'Removal report', graph_fields: [])
      validate_report!
      @candidate = find_candidate(candidate)
      @root = File.expand_path(root)
      @report_path = File.expand_path(report_path).delete_prefix(File.join(@root, ''))
      @config_path = config_path
      @timeout_seconds = normalize_timeout(timeout_seconds)
    end

    def plan
      {
        'schema_version' => 1,
        'candidate' => candidate_identity,
        'proof_obligations' => proof_obligations,
        'recommended_verification' => ['bundle exec rspec'],
        'policy' => 'preview_and_verify_in_isolated_copy'
      }
    end

    def patch_preview
      original, replacement, path = source_replacement
      return '' if original == replacement

      removed_start = candidate_line - 1
      removed_count = original.length - replacement.length
      removed_end = removed_start + removed_count
      hunk_start = [removed_start - 3, 0].max
      hunk_end = [removed_end + 3, original.length].min
      old_count = hunk_end - hunk_start
      new_count = old_count - removed_count
      new_start = new_count.zero? ? hunk_start : hunk_start + 1

      patch = "--- #{diff_path("a/#{path}")}\n+++ #{diff_path("b/#{path}")}\n"
      patch << "@@ -#{hunk_start + 1},#{old_count} +#{new_start},#{new_count} @@\n"
      (hunk_start...hunk_end).each do |index|
        line = original.fetch(index)
        patch << (index >= removed_start && index < removed_end ? '-' : ' ') << line
        patch << "\n\\ No newline at end of file\n" unless line.end_with?("\n")
      end
      patch
    end

    def verify(command)
      raise Error, 'verification command must not be empty' if command.empty?

      Dir.mktmpdir('necropsy-verify') do |directory|
        worktree = File.join(directory, File.basename(@root))
        FileUtils.cp_r(@root, worktree)
        apply_removal(worktree)
        stdout, stderr, status, timed_out = run_command(command, worktree)
        return {
          'candidate' => candidate_identity,
          'passed' => !timed_out && status&.success?,
          'status' => status&.exitstatus,
          'timed_out' => timed_out,
          'command' => command,
          'worktree' => 'temporary copy (removed after verification)',
          'stdout' => bounded(stdout),
          'stderr' => bounded(stderr)
        }
      end
    end

    private

    def candidate_identity
      node = @candidate.fetch('node', {})
      {
        'definition_id' => node['definition_id'],
        'symbol_id' => node['symbol_id'] || node['id'],
        'file' => node['file'],
        'line' => node['line'],
        'end_line' => node['end_line'],
        'classification' => @candidate['classification'],
        'actionability' => @candidate['actionability']
      }.compact
    end

    def proof_obligations
      health = @report.fetch('analysis_health', {})
      blockers = Array(@candidate['blockers'])
      statuses = {
        'source' => health.fetch('status', 'unknown') == 'complete' ? 'complete' : 'partial',
        'load' => @report.dig('diagnostics', 'unrooted_load_units') ? 'partial' : 'complete',
        'dispatch' => blockers.empty? ? 'complete' : 'partial',
        'framework' => blockers.empty? ? 'complete' : 'partial',
        'external_contract' => public_surface? ? 'review' : 'complete',
        'dynamic_evidence' => 'positive_only'
      }
      PROOF_OBLIGATIONS.to_h do |name|
        [name, { 'status' => statuses.fetch(name), 'required_action' => required_action(name, statuses.fetch(name)) }]
      end
    end

    def required_action(name, status)
      return 'no blocker recorded' if status == 'complete'
      return 'runtime observations are positive evidence only; review rare paths' if name == 'dynamic_evidence'

      "resolve or review #{name} evidence before removal"
    end

    def public_surface?
      %w[public protected].include?(@candidate.dig('node', 'visibility').to_s)
    end

    def source_replacement(root: @root)
      node = @candidate.fetch('node')
      path = safe_source_path(root, node.fetch('file'))
      raise Error, 'removal requires an unblocked review candidate' unless review_candidate?

      lines = read_source_lines(path)
      first = Integer(node.fetch('line'))
      last = Integer(node.fetch('end_line', first))
      raise Error, 'candidate source range is invalid' unless first.positive? && last >= first && last <= lines.length

      parsed = Prism.parse(lines.join)
      raise Error, 'candidate source contains invalid Ruby' if parsed.failure?

      statement = removal_statement(parsed.value.statements, first, last)
      unless statement && owns_source_lines?(statement, lines, first, last)
        raise Error, 'candidate source range must contain one standalone method definition'
      end

      validate_current_definition!(root, path, parsed, node, first, last)
      replacement = lines.dup
      replacement.slice!(first - 1, last - first + 1)
      raise Error, 'candidate source would contain invalid Ruby after removal' unless Prism.parse(replacement.join).success?

      [lines, replacement, node.fetch('file')]
    rescue KeyError, ArgumentError, TypeError, EncodingError, SystemCallError => e
      raise Error, "Could not build removal patch: #{e.message}"
    end

    def review_candidate?
      %w[unreachable unused].include?(@candidate['classification']) &&
        %w[review_candidate verified_candidate].include?(@candidate.fetch('actionability', 'review_candidate')) &&
        @candidate.fetch('analysis_completeness', 'complete') == 'complete' &&
        @candidate.fetch('blockers', []) == []
    end

    def removal_statement(statements, first, last)
      return unless statements.is_a?(Prism::StatementsNode)

      statements.body.each do |statement|
        location = statement.location
        next unless location.start_line <= first && location.end_line >= last

        case statement
        when Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode
          return removal_statement(statement.body, first, last)
        else
          return statement if location.start_line == first && location.end_line == last && removable_statement?(statement)
        end
      end
      nil
    end

    def removable_statement?(statement)
      return removable_def?(statement) if statement.is_a?(Prism::DefNode)
      return false unless statement.is_a?(Prism::CallNode) && (statement.receiver.nil? || statement.receiver.is_a?(Prism::SelfNode))

      arguments = statement.arguments&.arguments
      return false unless arguments&.one?

      argument = arguments.first
      case statement.name
      when :private, :protected, :public, :private_class_method, :public_class_method
        statement.block.nil? && argument.is_a?(Prism::DefNode) && removable_def?(argument)
      when :define_method, :define_singleton_method
        statement.block.is_a?(Prism::BlockNode) && (argument.is_a?(Prism::SymbolNode) || argument.is_a?(Prism::StringNode))
      end
    end

    def removable_def?(definition)
      receiver = definition.receiver
      receiver = receiver.parent while receiver.is_a?(Prism::ConstantPathNode)
      receiver.nil? || receiver.is_a?(Prism::SelfNode) || receiver.is_a?(Prism::ConstantReadNode)
    end

    def owns_source_lines?(statement, lines, first, last)
      location = statement.location
      before = lines.fetch(first - 1).b.byteslice(0, location.start_column)
      after = lines.fetch(last - 1).b.byteslice(location.end_column..)
      return false unless before.match?(/\A[ \t]*\z/) && after.match?(/\A[ \t]*(?:#[^\n]*)?\r?\n?\z/)

      # Heredoc contents can extend past the enclosing statement's location.
      pending = [statement]
      until pending.empty?
        node = pending.pop
        return false if node.deconstruct_keys(nil).values.grep(Prism::Location).any? { |part| part.end_line > last }

        pending.concat(node.compact_child_nodes)
      end
      true
    end

    def validate_current_definition!(root, path, parsed, report_node, first, last)
      root = File.realpath(root)
      config = Configuration.load(root: root, path: @config_path)
      project = Project.new(root: root, config: config)
      validate_snapshot!(project) if @report.key?('source_snapshot')
      relative = project.relative_path(path)
      scan = AstScanner.new(project: project, files: project.scan_files | [path]).scan(parsed_files: { path => parsed })
      matches = scan.nodes.select { |node| node.method? && node.file == relative && node.line == first && node.end_line == last }
      current = matches.first if scan.file_statuses[relative] == :complete && matches.one?
      unless current && matches_report_definition?(current, report_node)
        raise Error, 'candidate source no longer matches the reported definition and range. Rerun analysis.'
      end

      graph = CallGraph.new(scan)
      %i[runtime test].each do |domain|
        dependency = graph.matching_blockers(current, caller_domain: domain).find(&:declaration_dependency?)
        raise Error, "candidate source is required by a declaration. #{dependency.reason}" if dependency
      end
    end

    def validate_snapshot!(project)
      snapshot = @report['source_snapshot']
      if snapshot.is_a?(Hash) && snapshot['status'] == 'complete'
        verification = snapshot['verification']
        verified = !snapshot.key?('verification') || (verification.is_a?(Hash) && verification['status'] == 'match')
        current = project.snapshot_before_output(File.expand_path(@report_path, project.root), file_count: snapshot['files'])
        return if verified && current['status'] == 'complete' && current['sha256'] == snapshot['sha256']
      end

      raise Error, 'candidate source snapshot is unavailable or no longer matches. Rerun analysis.'
    end

    def matches_report_definition?(current, report_node)
      symbol = report_node['symbol_id'] || report_node['id']
      digest = report_node['body_digest']
      identity = report_node['definition_id'].to_s
      return false if current.symbol_id != symbol || (digest && current.body_digest != digest)
      return true unless identity.start_with?('def:v')

      current.definition_id == identity && (!report_node.key?('visibility') || current.visibility.to_s == report_node['visibility'])
    end

    def apply_removal(worktree)
      _original, replacement, node_path = source_replacement(root: worktree)
      path = safe_source_path(worktree, node_path)
      File.open(path, File::WRONLY | File::TRUNC | File::NOFOLLOW) do |file|
        file.write(replacement.join)
      end
    rescue Errno::ELOOP => e
      raise Error, "candidate source became a symlink during removal: #{e.message}"
    end

    def safe_source_path(root, relative_path)
      root = File.realpath(root)
      path = File.expand_path(relative_path, root)
      root_prefix = "#{root}/"
      raise Error, "candidate path escapes project root: #{relative_path}" unless path.start_with?(root_prefix)

      reject_symlink_components(root, path, relative_path)
      raise Error, "candidate source does not exist: #{relative_path}" unless File.file?(path)

      path
    rescue Errno::ENOENT => e
      raise Error, "candidate source does not exist: #{relative_path}: #{e.message}"
    end

    def reject_symlink_components(root, path, relative_path)
      relative = path.delete_prefix("#{root}/")
      current = root
      relative.split(File::SEPARATOR).each do |component|
        current = File.join(current, component)
        raise Error, "candidate path contains a symlink: #{relative_path}" if File.symlink?(current)
      end
    end

    def read_source_lines(path)
      File.open(path, File::RDONLY | File::NOFOLLOW, &:readlines)
    rescue Errno::ELOOP => e
      raise Error, "candidate source is a symlink: #{e.message}"
    end

    def diff_path(path)
      escaped = path.b.gsub(/[\x00-\x1f\x7f-\xff"\\]/n) { |byte| format('\\%03o', byte.ord) }
      return %("#{escaped}") if escaped != path.b

      path.include?(' ') ? "#{path}\t" : path
    end

    def candidate_line
      Integer(@candidate.dig('node', 'line'))
    end

    def find_candidate(identifier)
      candidates = Array(@report['findings']).select do |finding|
        node = finding['node'] || {}
        [node['definition_id'], node['id'], node['symbol_id']].include?(identifier)
      end
      raise Error, "Candidate not found: #{identifier}" if candidates.empty?
      raise Error, "Candidate is ambiguous; use a physical definition ID: #{identifier}" if candidates.length > 1

      candidates.first
    end

    def validate_report!
      findings = @report['findings']
      raise Error, 'Removal report must contain findings' unless findings.is_a?(Array)
      raise Error, 'Removal report findings must contain mappings' unless findings.all?(Hash)
      raise Error, 'Removal report finding nodes must contain mappings' unless
        findings.all? { |finding| !finding.key?('node') || finding['node'].is_a?(Hash) }
    end

    def normalize_timeout(value)
      seconds = Float(value)
      raise Error, 'verification timeout must be positive and finite' unless seconds.positive? && seconds.finite?

      seconds
    rescue ArgumentError, TypeError
      raise Error, 'verification timeout must be positive and finite'
    end

    def run_command(command, worktree)
      stdout_chunks = []
      stderr_chunks = []
      timed_out = false
      status = nil

      Open3.popen3(*command, chdir: worktree, pgroup: true) do |stdin, stdout, stderr, wait_thread|
        stdin.close
        readers = [stdout, stderr].zip([stdout_chunks, stderr_chunks]).map do |io, chunks|
          Thread.new { read_output(io, chunks) }
        end
        begin
          status = Timeout.timeout(@timeout_seconds) do
            command_status = wait_thread.value
            readers.each(&:join)
            command_status
          end
        rescue Timeout::Error
          timed_out = true
          terminate_process(wait_thread.pid)
        ensure
          stdout.close unless stdout.closed?
          stderr.close unless stderr.closed?
          readers.each(&:join)
        end
      end

      [stdout_chunks.join, stderr_chunks.join, status, timed_out]
    end

    def read_output(io, chunks)
      stored = 0
      loop do
        part = io.read(1_024)
        break unless part

        remaining = OUTPUT_LIMIT - stored
        if remaining.positive?
          chunks << part.byteslice(0, remaining)
          stored += [part.bytesize, remaining].min
        end
      end
    rescue IOError, Errno::EBADF
      nil
    end

    def terminate_process(pid)
      Process.kill('TERM', -pid)
      Process.kill('KILL', -pid)
    rescue Errno::ESRCH
      nil
    end

    def bounded(value)
      value.byteslice(0, OUTPUT_LIMIT).force_encoding(Encoding::UTF_8).scrub('')
    end
  end
end
