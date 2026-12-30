# frozen_string_literal: true

require_relative 'forwarded_rest'

module Necropsy
  module Analyzers
    module Static
      class ForwardedArities
        def self.pack_keywords?(signature)
          signature && !signature['accepts_keywords'] && !signature['no_keywords']
        end

        def self.positional_count(site, signature)
          arguments = site.metadata.fetch('arguments')
          count = arguments.fetch('positional_count')
          count -= 1 if site.metadata['unbound_receiver'] && site.message == 'bind_call'
          count += 1 if pack_keywords?(signature) && (arguments.fetch('keywords').any? || site.metadata['non_symbol_keywords'])
          count
        end

        def initialize(graph, callers, &targets)
          @graph = graph
          @callers = callers
          @targets = targets
          @counts = {}
          @sources = []
          @limits = {}
        end

        def entry?(id)
          @entries ||= @graph.entry_points.to_set(&:definition_id)
          @entries.include?(id)
        end

        def matches?(site, requirement)
          !requirement || @sources.fetch(requirement.last).include?(site)
        end

        def each_size(site, requirement, target)
          collect(site.caller_id) unless @counts.key?(site.caller_id)
          required, group = requirement
          signature = @graph.method_signatures[target]
          counts = @counts.fetch(site.caller_id)
          excluded = site.metadata['forwarded_keywords_except']
          packed = excluded && self.class.pack_keywords?(signature) && keyword_names(site).empty?
          0.upto(packed ? 1 : 0) do |extra|
            call = extra.zero? ? site : with_keyword_hash(site)
            each_match(call, counts, required, target) do |projection, count, origins|
              origins.each do |source, keys|
                next if group && group != source
                next if packed && keys && (keys - excluded).empty? != extra.zero?

                yield call, projection, count && [count, source], @sources.fetch(source), keys
              end
            end
          end
        end

        private

        def keyword_names(site)
          names = site.metadata.dig('arguments', 'keywords')
          site.metadata['non_symbol_keywords'] ? names + [:non_symbol] : names
        end

        def with_keyword_hash(site)
          arguments = site.metadata.fetch('arguments')
          adjusted = arguments.merge('positional_count' => arguments.fetch('positional_count') + 1)
          site.with(metadata: site.metadata.merge('arguments' => adjusted))
        end

        def each_match(site, counts, required, target)
          signature = @graph.method_signatures[target]
          rest = site.metadata['forwarded_rest']
          fixed = self.class.positional_count(site, signature)
          unless rest
            return if required && required != fixed
            return if signature&.fetch('complete', false) && !(signature.fetch('minimum_positionals')..signature['maximum_positionals']).cover?(fixed)

            counts.each { |count, origins| yield nil, count, origins }
            return
          end

          copies = rest.fetch('indices').size
          fixed -= copies
          if (unknown = counts[nil])
            minimum = required || signature&.fetch('minimum_positionals', 0) || 0
            first = ([minimum - fixed, 0].max + copies - 1) / copies
            last = required ? first : [first, positional_width(signature)].max
            first = 0 if rest['writes']
            first.upto(last) { |size| yield ForwardedRest.new(rest, size), nil, unknown }
          end
          if !rest['writes'] && required && required > fixed && required != @limits[target]
            size, remainder = (required - fixed).divmod(copies)
            count = size + rest.fetch('leading') + rest.fetch('trailing')
            yield ForwardedRest.new(rest, size), count, counts[count] if remainder.zero? && counts.key?(count)
            return
          end

          counts.each do |count, origins|
            next unless count

            projection = ForwardedRest.new(rest, rest_size(rest, count))
            expanded = fixed + copies + projection.size_delta
            next if required && expanded != required && !(required == @limits[target] && expanded > required)

            yield projection, count, origins
          end
        end

        def collect(root)
          pending = [root]
          edges = { root => [] }
          inputs = {}
          width = 0
          pending.each do |id|
            next if @counts.key?(id)

            @counts[id] = {}
            target = @graph.nodes.exact(id)
            next unless target

            incoming = @callers[target.name].fetch(id, [])
            inputs[[id, nil]] = [nil] if incoming.empty? || entry?(id)
            incoming.each do |site|
              rest = site.metadata['forwarded_rest']
              implicit = site.metadata['alias_method'] || (site.metadata['zsuper'] && !site.metadata['conversion_arguments'])
              if rest || site.metadata['forwarded_keywords_except'] || implicit
                (edges[site.caller_id] ||= []) << [id, site, rest]
                width += rest.fetch('leading') + rest.fetch('trailing') + self.class.positional_count(site, @graph.method_signatures[id]) if rest
                pending << site.caller_id
              else
                signature = @graph.method_signatures[id]
                count = self.class.positional_count(site, signature)
                keys = self.class.pack_keywords?(signature) ? [] : keyword_names(site)
                (inputs[[id, count, keys]] ||= []) << site
                (inputs[[id, nil]] ||= []) << site unless site.metadata.dig('arguments', 'complete')
              end
            end
          end
          propagate(edges, inputs, width)
        end

        def propagate(edges, inputs, width)
          seeds = inputs.map do |(id, count, keys), sites|
            @sources << Set.new.compare_by_identity.merge(sites)
            [id, count, @sources.length - 1, keys]
          end
          edges.each_key do |id|
            @counts.fetch(id).each do |count, origins|
              origins.each { |source, keys| seeds << [id, count, source, keys] }
            end
          end
          limit = 1 + width + (seeds.filter_map { |_, count, _| count }.max || 0)
          ceiling = nil
          seen = {}
          seeds.each do |id, count, source, keys|
            if count && count > limit
              ceiling ||= limit + forwarded_width(edges)
              if count >= ceiling
                count = ceiling
                @limits[id] = ceiling
              end
            end
            state = [id, count, source]
            if seen.key?(state)
              next if seen[state].nil? || seen[state] == keys

              keys = nil
            end
            seen[state] = keys
            (@counts.fetch(id)[count] ||= {})[source] = keys
            edges[id]&.each do |destination, site, rest|
              expanded, keywords = expand(site, @graph.method_signatures[destination], rest, count, keys)
              seeds << [destination, expanded, source, keywords]
            end
          end
        end

        def expand(site, signature, rest, count, keys)
          excluded = site.metadata['forwarded_keywords_except']
          return [count, keys] unless rest || excluded

          expanded = self.class.positional_count(site, signature)
          if rest && count
            size = rest_size(rest, count)
            expanded += rest['writes'] ? ForwardedRest.new(rest, size).size_delta : (size - 1) * rest.fetch('indices').size
          end
          expanded = nil if rest && !count
          explicit = keyword_names(site)
          forwarded = excluded ? keys && (keys - excluded) : []
          if self.class.pack_keywords?(signature)
            if explicit.empty? && expanded
              expanded = nil unless forwarded
              expanded += 1 if forwarded&.any?
            end
            [expanded, []]
          else
            [expanded, forwarded && (explicit | forwarded)]
          end
        end

        def forwarded_width(edges)
          pending = edges.keys
          seen = Set.new
          width = 0
          pending.each do |id|
            next unless seen.add?(id)

            width += positional_width(@graph.method_signatures[id])
            @graph.call_sites_for_caller(id).each do |site|
              next unless site.metadata['forwarded_rest'] || site.metadata['alias_method'] || site.metadata['zsuper']

              @targets.call(site).each { |target| pending << target.graph_id }
            end
          end
          width
        end

        def positional_width(signature)
          return 0 unless signature

          signature['maximum_positionals'] || (signature.fetch('minimum_positionals', 0) + signature.fetch('optional_positionals', 0))
        end

        def rest_size(rest, count)
          [count - rest.fetch('leading') - rest.fetch('trailing'), 0].max
        end
      end
    end
  end
end
