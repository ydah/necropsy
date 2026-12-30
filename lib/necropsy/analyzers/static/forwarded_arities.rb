# frozen_string_literal: true

module Necropsy
  module Analyzers
    module Static
      class ForwardedArities
        def initialize(graph, callers)
          @graph = graph
          @callers = callers
          @counts = {}
        end

        def each_size(site, required)
          rest = site.metadata.fetch('forwarded_rest')
          collect(site.caller_id) unless @counts.key?(site.caller_id)
          @counts.fetch(site.caller_id).each do |count|
            size = rest_size(rest, count)
            next if required && expanded_count(site, rest, size) != required

            yield size, count
          end
        end

        private

        def collect(root)
          pending = [root]
          edges = {}
          seeds = []
          width = 0
          pending.each do |id|
            next if @counts.key?(id)

            @counts[id] = Set.new
            target = @graph.nodes.exact(id)
            next unless target

            incoming = @callers[target.name].fetch(id, [])
            incoming.each do |site|
              next if site.metadata['unknown_zsuper_rest']

              rest = site.metadata['forwarded_rest']
              if rest || site.metadata['alias_method'] || (site.metadata['zsuper'] && !site.metadata['zsuper_arguments'])
                (edges[site.caller_id] ||= []) << [id, site, rest]
                width += rest.fetch('leading') + rest.fetch('trailing') + positional_count(site) if rest
                if @counts.key?(site.caller_id)
                  @counts[site.caller_id].each { |count| seeds << [site.caller_id, count, 0] }
                else
                  pending << site.caller_id
                end
              else
                seeds << [id, positional_count(site), 0]
              end
            end
          end
          propagate(edges, seeds, width)
        end

        def propagate(edges, seeds, width)
          limit = width + (seeds.map { |_, count, _| count }.max || 0)
          required = nil
          seen = Set.new
          seeds.each do |id, count, depth|
            if depth > edges.size && count > limit
              required ||= limit + forwarded_width(edges)
              next if count > required
            end
            next unless seen.add?([id, count])

            @counts.fetch(id) << count
            edges[id]&.each do |destination, site, rest|
              expanded = rest ? expanded_count(site, rest, rest_size(rest, count)) : count
              seeds << [destination, expanded, depth + 1]
            end
          end
        end

        def forwarded_width(edges)
          edges.each_key.sum do |id|
            @graph.call_sites_for_caller(id).filter_map do |site|
              next unless site.metadata['forwarded_rest']

              @graph.method_lookup(site).targets.filter_map do |target|
                signature = @graph.method_signatures[target.graph_id]
                signature['maximum_positionals'] || signature['minimum_positionals'] if signature
              end.max
            end.max.to_i
          end
        end

        def positional_count(site)
          offset = site.metadata['unbound_receiver'] && site.message == 'bind_call' ? 1 : 0
          site.metadata.dig('arguments', 'positional_count') - offset
        end

        def rest_size(rest, count)
          [count - rest.fetch('leading') - rest.fetch('trailing'), 0].max
        end

        def expanded_count(site, rest, size)
          positional_count(site) + ((size - 1) * rest.fetch('indices').size)
        end
      end
    end
  end
end
