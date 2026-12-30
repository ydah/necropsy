# frozen_string_literal: true

require 'fileutils'
require 'open3'
require 'pathname'
require 'rubygems/package'
require 'tmpdir'

module Necropsy
  module Guardrail
    class RevisionDiff
      def self.compare(root:, base_revision:, head_revision: nil, config_path: nil)
        new(root: root, base_revision: base_revision, head_revision: head_revision, config_path: config_path).compare
      end

      def initialize(root:, base_revision:, head_revision:, config_path:)
        @root = File.realpath(root)
        @base_revision = base_revision.to_s
        @head_revision = head_revision&.to_s
        @config_path = config_path
        raise Error, 'base revision must not be empty' if @base_revision.empty?
        raise Error, 'head revision must not be empty' if @head_revision == ''
      rescue Errno::ENOENT => e
        raise Error, "Git repository root does not exist: #{e.message}"
      end

      def compare
        base = archived_report(@base_revision)
        head = @head_revision ? archived_report(@head_revision) : analyze_revision(@root, @config_path)
        Diff.new(base: base, head: head).compare
      end

      private

      def archived_report(revision)
        Dir.mktmpdir('necropsy-revision-diff') do |directory|
          analyze_revision(materialize_revision(directory, revision), revision_config_path)
        end
      end

      def analyze_revision(root, config_path)
        report = Necropsy.analyze(root: root, config_path: config_path)
        graph = report.graph
        comparison = {
          'nodes' => graph.nodes.each_value.map(&:to_h),
          'edges' => graph.each_edge.map(&:to_h),
          'entry_points' => graph.entry_points.map(&:to_h),
          'resolutions' => graph.resolution_records.map do |record|
            { 'call_site_id' => record.resolution.call_site_id, 'status' => record.resolution.status.to_s }
          end
        }
        report.to_h.merge('root' => @root, 'graph' => comparison)
      end

      def revision_config_path
        return unless @config_path
        return @config_path unless Pathname.new(@config_path).absolute?

        relative = Pathname.new(@config_path).relative_path_from(Pathname.new(@root)).to_s
        raise Error, 'absolute config path must be inside the Git repository root' if relative.start_with?('../')

        relative
      rescue ArgumentError => e
        raise Error, "Could not resolve revision config path: #{e.message}"
      end

      def materialize_revision(directory, revision)
        destination = File.join(directory, 'project')
        FileUtils.mkdir_p(destination)
        archive = File.join(directory, 'revision.tar')
        _, stderr, status = Open3.capture3(
          'git', '-C', @root, 'archive', '--format=tar', "--output=#{archive}", resolve_revision(revision)
        )
        unless status.success?
          detail = stderr.strip.empty? ? 'unknown git error' : stderr.strip
          raise Error, "Could not materialize Git revision #{revision}: #{detail}"
        end

        File.open(archive, 'rb') { |io| extract_archive(io, destination) }
        File.unlink(archive)
        destination
      rescue SystemCallError => e
        raise Error, "Could not materialize Git revision #{revision}: #{e.message}"
      end

      def resolve_revision(revision)
        stdout, stderr, status = Open3.capture3(
          'git', '-C', @root, 'rev-parse', '--verify', '--end-of-options', "#{revision}^{commit}"
        )
        resolved = stdout.strip
        return resolved if status.success? && resolved.match?(/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/)

        detail = stderr.strip.empty? ? 'not a commit revision' : stderr.strip
        raise Error, "Could not resolve Git revision #{revision}: #{detail}"
      end

      def extract_archive(archive, destination)
        extended_path = nil
        Gem::Package::TarReader.new(archive).each do |entry|
          if entry.header.typeflag == 'x'
            extended_path = pax_path(entry.read)
            next
          end

          relative = (extended_path || entry.full_name).sub(%r{\A\./}, '')
          extended_path = nil
          path = safe_archive_path(destination, relative)
          if entry.directory?
            FileUtils.mkdir_p(path)
          elsif entry.symlink?
            raise Error, "Git revision contains unsupported symlink: #{relative}"
          elsif entry.file?
            FileUtils.mkdir_p(File.dirname(path))
            # An explicit offset leaves the archive cursor under TarReader's control.
            File.open(path, 'wb') { |file| IO.copy_stream(archive, file, entry.header.size, archive.pos) }
            File.chmod(entry.header.mode & 0o7777, path)
          end
        end
      rescue Gem::Package::TarInvalidError, IOError => e
        raise Error, "Could not extract Git revision: #{e.message}"
      end

      def pax_path(data)
        # PAX counts bytes including the length prefix and allows newlines in paths.
        data = data.b
        offset = 0
        path = nil
        while offset < data.bytesize
          prefix = /\G(\d+) ([^=]+)=/.match(data, offset)
          raise Error, 'Invalid Git archive extended header' unless prefix

          offset += prefix[1].to_i
          unless offset > prefix.end(0) && offset <= data.bytesize && data.getbyte(offset - 1) == 10
            raise Error, 'Invalid Git archive extended record length'
          end

          path = data.byteslice(prefix.end(0)...(offset - 1)) if prefix[2] == 'path'
        end
        path&.force_encoding(Encoding::UTF_8)
      end

      def safe_archive_path(destination, relative)
        path = File.expand_path(relative, destination)
        prefix = "#{File.expand_path(destination)}/"
        raise Error, "Git revision archive path escapes its root: #{relative}" unless path.start_with?(prefix)

        path
      end
    end
  end
end
