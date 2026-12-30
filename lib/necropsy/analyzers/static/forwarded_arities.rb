# frozen_string_literal: true

module Necropsy
  module Analyzers
    module Static
      class ForwardedArities
        def self.positional_count(site, signature)
          arguments = site.metadata.fetch('arguments')
          count = arguments.fetch('positional_count')
          count -= 1 if site.metadata['unbound_receiver'] && site.message == 'bind_call'
          count += 1 if arguments.fetch('keywords').any? && signature && !signature['accepts_keywords'] && !signature['no_keywords']
          count
        end

        def initialize(graph, callers, &targets)
          @graph = graph
          @callers = callers
          @targets = targets
          @counts = {}
          @limits = {}
        end

        def entry?(id)
          @entries ||= @graph.entry_points.to_set(&:definition_id)
          @entries.include?(id)
        end

        def each_size(site, required, target)
          rest = site.metadata.fetch('forwarded_rest')
          collect(site.caller_id) unless @counts.key?(site.caller_id)
          signature = @graph.method_signatures[target]
          counts = @counts.fetch(site.caller_id)
          copies = rest.fetch('indices').size
          fixed = self.class.positional_count(site, signature) - copies
          if (unknown = counts[nil])
            minimum = required || signature&.fetch('minimum_positionals', 0) || 0
            size = ([minimum - fixed, 0].max + copies - 1) / copies
            yield size, nil, unknown
          end
          if required && required > fixed && required != @limits[target]
            size, remainder = (required - fixed).divmod(copies)
            count = size + rest.fetch('leading') + rest.fetch('trailing')
            yield size, count, counts[count] if remainder.zero? && counts.key?(count)
            return
          end

          counts.each do |count, origins|
            next unless count

            size = rest_size(rest, count)
            expanded = fixed + (size * copies)
            next if required && expanded != required && !(required == @limits[target] && expanded > required)

            yield size, count, origins
          end
        end

        private

        def collect(root)
          pending = [root]
          edges = { root => [] }
          seeds = []
          width = 0
          pending.each do |id|
            next if @counts.key?(id)

            @counts[id] = {}
            target = @graph.nodes.exact(id)
            next unless target

            incoming = @callers[target.name].fetch(id, [])
            seeds << [id, nil, nil] if incoming.empty? || entry?(id)
            incoming.each do |site|
              rest = site.metadata['forwarded_rest']
              if rest || site.metadata['alias_method'] || (site.metadata['zsuper'] && !site.metadata['zsuper_arguments'])
                (edges[site.caller_id] ||= []) << [id, site, rest]
                width += rest.fetch('leading') + rest.fetch('trailing') + self.class.positional_count(site, @graph.method_signatures[id]) if rest
                pending << site.caller_id
              else
                count = self.class.positional_count(site, @graph.method_signatures[id])
                seeds << [id, count, site]
                seeds << [id, nil, site] unless site.metadata.dig('arguments', 'complete')
              end
            end
          end
          propagate(edges, seeds, width)
        end

        def propagate(edges, seeds, width)
          edges.each_key do |id|
            @counts.fetch(id).each do |count, origins|
              origins.each_value { |origin| seeds << [id, count, origin] }
            end
          end
          # Beyond every observable parameter, repeated splats can only add more middle arguments.
          limit = 1 + width + (seeds.filter_map { |_, count, _| count }.max || 0)
          ceiling = nil
          seen = Set.new
          seeds.each do |id, count, origin|
            if count && count > limit
              ceiling ||= limit + forwarded_width(edges)
              if count >= ceiling
                count = ceiling
                @limits[id] = ceiling
              end
            end
            next unless seen.add?([id, count, origin&.call_site_id])

            (@counts.fetch(id)[count] ||= {})[origin&.call_site_id] = origin
            edges[id]&.each do |destination, site, rest|
              expanded = count
              if rest && count
                fixed = self.class.positional_count(site, @graph.method_signatures[destination])
                expanded = fixed + ((rest_size(rest, count) - 1) * rest.fetch('indices').size)
              end
              seeds << [destination, expanded, origin]
            end
          end
        end

        def forwarded_width(edges)
          pending = edges.keys
          seen = Set.new
          width = 0
          pending.each do |id|
            next unless seen.add?(id)

            signature = @graph.method_signatures[id]
            if signature
              width += signature['maximum_positionals'] ||
                       (signature.fetch('minimum_positionals', 0) + signature.fetch('optional_positionals', 0))
            end
            @graph.call_sites_for_caller(id).each do |site|
              next unless site.metadata['forwarded_rest'] || site.metadata['alias_method'] || site.metadata['zsuper']

              @targets.call(site).each { |target| pending << target.graph_id }
            end
          end
          width
        end

        def rest_size(rest, count)
          [count - rest.fetch('leading') - rest.fetch('trailing'), 0].max
        end
      end
    end
  end
end
