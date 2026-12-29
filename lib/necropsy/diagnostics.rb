# frozen_string_literal: true

require 'json'
require 'shellwords'
require_relative 'why_not_explanation'
require_relative 'why_not_renderer'

module Necropsy
  class Diagnostics
    FORMATS = %i[human json].freeze

    def initialize(report)
      raise Error, 'Reachability witnesses are unavailable for this report' unless report.reachability

      @report = report
    end

    def why(node_id)
      lookup = graph.nodes.lookup(node_id)
      return with_source_incompleteness(ambiguous_payload(lookup)) if lookup.ambiguous?
      return with_source_incompleteness(missing_payload(node_id)) if lookup.missing?

      node = lookup.node

      graph_id = node.graph_id
      runtime_path = reachability.witness(graph_id)
      return with_source_incompleteness(alive_payload(node, runtime_path, :runtime)) if runtime_path

      external_path = reachability.witness(graph_id, kind: :external)
      return with_source_incompleteness(alive_payload(node, external_path, :external)) if external_path

      finding = report.finding_for_definition(graph_id)
      return with_source_incompleteness(dead_payload(node, finding)) if finding&.classification == :blocked

      test_path = reachability.witness(graph_id, kind: :test)
      return with_source_incompleteness(alive_payload(node, test_path, :test)) if test_path

      observed_evidences = graph.alive_evidences(graph_id)
      if observed_evidences.any?
        payload = {
          'status' => 'alive',
          'kind' => 'observed',
          'node' => node.to_h,
          'evidences' => observed_evidences.map(&:to_h)
        }
        return with_source_incompleteness(payload)
      end

      with_source_incompleteness(dead_payload(node, finding))
    end

    def explain(node_id)
      lookup = graph.nodes.lookup(node_id)
      return with_source_incompleteness(ambiguous_payload(lookup)) if lookup.ambiguous?
      return with_source_incompleteness(missing_payload(node_id)) if lookup.missing?

      node = lookup.node

      finding = report.finding_for_definition(node.graph_id)
      return with_source_incompleteness({ 'status' => 'alive', 'node' => node.to_h }) unless finding

      payload = {
        'status' => 'finding',
        'node' => node.to_h,
        'classification' => finding.classification.to_s,
        'confidence' => finding.confidence.to_s,
        'score' => finding.score,
        'components' => finding.score_components.map(&:to_h),
        'reasons' => finding.reasons,
        'blockers' => finding.blockers.map(&:to_h)
      }
      with_source_incompleteness(payload)
    end

    def why_not(node_id)
      lookup = graph.nodes.lookup(node_id)
      return with_source_incompleteness(ambiguous_payload(lookup)) if lookup.ambiguous?
      return with_source_incompleteness(missing_payload(node_id)) if lookup.missing?

      WhyNotExplanation.new(report).call(lookup.node)
    end

    def render(payload, format: :human)
      normalized = format.to_sym
      raise Error, "Diagnostics support only human or json output, not #{format}" unless FORMATS.include?(normalized)

      return JSON.pretty_generate(payload) if normalized == :json

      render_human(payload)
    end

    private

    attr_reader :report

    def graph
      report.graph
    end

    def reachability
      report.reachability
    end

    def alive_payload(node, path, kind)
      {
        'status' => 'alive',
        'kind' => kind.to_s,
        'node' => node.to_h,
        'path' => path.each_with_index.map do |node_id, index|
          caller_id = index.positive? ? path[index - 1] : nil
          path_step(node_id, caller_id, kind)
        end
      }
    end

    def path_step(node_id, caller_id, root_domain)
      step = { 'node' => graph.nodes.fetch(node_id).to_h }
      roots = graph.entry_points.select do |candidate|
        candidate.node_id == node_id && candidate.domain == root_domain
      end.sort_by { |candidate| [candidate.reason.to_s, BoundedCanonicalizer.dump(candidate.evidence)] }
      if roots.any?
        step['entry_reason'] = roots.first.reason.to_s
        step['root_domain'] = root_domain.to_s
        step['root_provenance'] = roots.map(&:to_h)
      end
      return step unless caller_id

      evidences = graph.edges_from(caller_id, domain: root_domain).fetch(node_id, [])
      step['edge'] = {
        'caller_id' => caller_id,
        'callee_id' => node_id,
        'caller' => graph.nodes.fetch(caller_id).to_h,
        'callee' => graph.nodes.fetch(node_id).to_h,
        'evidences' => evidences.map(&:to_h)
      }
      step
    end

    def dead_payload(node, finding)
      blockers = finding ? finding.blockers : graph.matching_blockers(node)
      {
        'status' => finding&.classification == :blocked ? 'blocked' : 'dead',
        'node' => node.to_h,
        'classification' => finding&.classification&.to_s,
        'nearest_alive' => nearest_alive(node.graph_id),
        'uncertainties' => graph.uncertainties(node.graph_id),
        'blockers' => blockers.map(&:to_h)
      }
    end

    def nearest_alive(node_id)
      kinds = reachability.runtime_alive.to_h { |id| [id, 'runtime'] }
      reachability.external_alive.each { |id| kinds[id] ||= 'external' }
      reachability.test_alive.each { |id| kinds[id] ||= 'test' }
      visited = { node_id => 0 }
      queue = [node_id]

      until queue.empty?
        current = queue.shift
        neighbors(current).each do |neighbor|
          next if visited.key?(neighbor)

          distance = visited.fetch(current) + 1
          if kinds.key?(neighbor)
            node = graph.nodes.fetch(neighbor)
            return {
              'node_id' => neighbor,
              'symbol_id' => node.symbol_id,
              'definition_id' => node.definition_id,
              'node' => node.to_h,
              'kind' => kinds.fetch(neighbor),
              'distance' => distance
            }
          end

          visited[neighbor] = distance
          queue << neighbor
        end
      end
      nil
    end

    def ambiguous_payload(lookup)
      {
        'status' => 'ambiguous',
        'node_id' => lookup.identifier,
        'definitions' => lookup.definitions.map do |definition|
          {
            'symbol_id' => definition.symbol_id,
            'definition_id' => definition.definition_id,
            'file' => definition.file,
            'line' => definition.line,
            'commands' => {
              'why' => diagnostic_command('why', definition.definition_id),
              'why_not' => diagnostic_command('why-not', definition.definition_id),
              'explain' => diagnostic_command('explain', definition.definition_id)
            }
          }
        end
      }
    end

    def diagnostic_command(command, definition_id)
      "bundle exec necropsy #{command} #{Shellwords.escape(definition_id)} --root #{Shellwords.escape(report.root)}"
    end

    def neighbors(node_id)
      outgoing = graph.edges_from(node_id).keys
      incoming = graph.incoming_edges(node_id).map(&:caller_id)
      (outgoing + incoming).uniq.sort
    end

    def missing_payload(node_id)
      terms = [node_id, node_id.split(/[.#]/).last].compact.map(&:downcase).reject { |term| term.length < 2 }
      suggestions = graph.nodes.values.map(&:symbol_id).uniq.select do |candidate|
        terms.any? { |term| candidate.downcase[term] }
      end.sort.first(10)
      { 'status' => 'not_found', 'node_id' => node_id, 'suggestions' => suggestions }
    end

    def render_human(payload)
      rendered = case payload.fetch('status')
                 when 'alive' then render_alive(payload)
                 when 'dead', 'blocked' then render_dead(payload)
                 when 'finding' then render_explanation(payload)
                 when 'why_not' then WhyNotRenderer.new(payload).render
                 when 'ambiguous' then render_ambiguous(payload)
                 when 'not_found' then render_missing(payload)
                 end
      append_source_incompleteness(rendered, payload)
    end

    def render_alive(payload)
      return "#{node_reference(payload.fetch('node'))} is alive and has no dead-code finding." unless payload.key?('kind')

      lines = ["Alive (#{payload.fetch('kind')}): #{node_reference(payload.fetch('node'))}"]
      payload.fetch('path', []).each_with_index do |step, index|
        suffix = step['entry_reason'] ? " entry=#{step['entry_reason']}" : ''
        suffix += " domain=#{step['root_domain']}" if step['root_domain']
        lines << "  #{index}. #{node_reference(step.fetch('node'))}#{suffix}"
        Array(step.dig('edge', 'evidences')).each { |evidence| lines << render_evidence(evidence) }
      end
      payload.fetch('evidences', []).each { |evidence| lines << render_evidence(evidence) }
      lines.join("\n")
    end

    def render_evidence(evidence)
      metadata = evidence.fetch('metadata', {})
      location = [metadata['file'], metadata['line']].compact.join(':')
      suffix = location.empty? ? '' : " at #{location}"
      "     via #{evidence['analyzer']} weight=#{evidence['weight']}#{suffix}: #{evidence['details']}"
    end

    def render_dead(payload)
      heading = payload['status'] == 'blocked' ? 'Blocked' : 'Dead'
      lines = ["#{heading}: #{node_reference(payload.fetch('node'))}"]
      lines << "Classification: #{payload['classification']}" if payload['classification']
      nearest = payload['nearest_alive']
      lines << if nearest
                 "Nearest alive: #{node_reference(nearest['node'])} " \
                   "(#{nearest['kind']}, distance #{nearest['distance']})"
               else
                 'Nearest alive: none'
               end
      lines << 'Uncertainties: none' if payload.fetch('uncertainties').empty?
      payload.fetch('uncertainties').each { |message| lines << "Uncertainty: #{message}" }
      append_blockers(lines, payload.fetch('blockers', []))
      lines.join("\n")
    end

    def render_explanation(payload)
      lines = [
        "#{node_reference(payload.fetch('node'))}: #{payload['classification']}",
        "Confidence: #{payload['confidence']} (score #{format('%.2f', payload['score'])})"
      ]
      payload.fetch('components').each do |component|
        lines << format(
          '  %<name>-28s %<value>+0.2f  %<details>s',
          name: component['name'], value: component['value'], details: component['details']
        )
      end
      lines << format('  %<name>-28s  %<value>0.2f', name: 'total', value: payload['score'])
      append_blockers(lines, payload.fetch('blockers', []))
      lines.join("\n")
    end

    def render_ambiguous(payload)
      definitions = payload.fetch('definitions')
      lines = [
        "Ambiguous symbol ID: #{payload['node_id']}",
        "Matched #{definitions.length} physical definitions:"
      ]
      definitions.each do |definition|
        lines << "  #{definition['symbol_id']} [#{definition['definition_id']}] " \
                 "#{definition['file']}:#{definition['line']}"
        lines << "    why: #{definition.dig('commands', 'why')}"
        lines << "    why-not: #{definition.dig('commands', 'why_not')}"
        lines << "    explain: #{definition.dig('commands', 'explain')}"
      end
      lines.join("\n")
    end

    def append_blockers(lines, blockers)
      blockers.each do |blocker|
        metadata = blocker.fetch('metadata', {})
        location = [metadata['file'], metadata['line']].compact.join(':')
        caller = metadata['caller_id'] ? " caller=#{metadata['caller_id']}" : ''
        lines << "Blocker: #{blocker['kind']} at #{location}#{caller}"
        lines << "  Scope: #{blocker['scope_kind']}=#{blocker['scope_value'].inspect} message=#{metadata['message']}"
        lines << "  Reason: #{blocker['reason']}"
        lines << "  Match: #{metadata['snippet']}" if metadata['snippet']
      end
    end

    def render_missing(payload)
      lines = ["Node not found: #{payload['node_id']}"]
      lines << "Suggestions: #{payload['suggestions'].join(', ')}" unless payload['suggestions'].empty?
      lines.join("\n")
    end

    def node_reference(node)
      return 'unknown definition' unless node

      symbol_id = node['symbol_id'] || node['id']
      definition_id = node['definition_id'] || node['id']
      "#{symbol_id} [#{definition_id}]"
    end

    def with_source_incompleteness(payload)
      return payload if graph.incomplete_files.empty?

      payload.merge('source_incompleteness' => graph.source_incompleteness)
    end

    def append_source_incompleteness(rendered, payload)
      diagnostic = payload['source_incompleteness']
      return rendered unless diagnostic

      lines = [rendered, "Incomplete source files: #{diagnostic['incomplete_files']}"]
      diagnostic.fetch('files').each do |file|
        errors = file.fetch('errors')
        if errors.empty?
          lines << "  #{file['file']}:1 [#{file['status']}]"
        else
          errors.each do |error|
            lines << "  #{error['file']}:#{error['line']} [#{error['type']}] #{error['message']}"
          end
        end
      end
      lines.join("\n")
    end
  end
end
