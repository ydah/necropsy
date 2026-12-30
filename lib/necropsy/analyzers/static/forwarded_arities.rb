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
          @sources = []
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
            first = ([minimum - fixed, 0].max + copies - 1) / copies
            last = required ? first : [first, positional_width(signature)].max
            first.upto(last) do |size|
              unknown.each { |source| yield size, nil, @sources.fetch(source) }
            end
          end
          if required && required > fixed && required != @limits[target]
            size, remainder = (required - fixed).divmod(copies)
            count = size + rest.fetch('leading') + rest.fetch('trailing')
            counts[count]&.each { |source| yield size, count, @sources.fetch(source) } if remainder.zero?
            return
          end

          counts.each do |count, origins|
            next unless count

            size = rest_size(rest, count)
            expanded = fixed + (size * copies)
            next if required && expanded != required && !(required == @limits[target] && expanded > required)

            origins.each { |source| yield size, count, @sources.fetch(source) }
          end
        end

        private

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
              if rest || site.metadata['alias_method'] || (site.metadata['zsuper'] && !site.metadata['zsuper_arguments'])
                (edges[site.caller_id] ||= []) << [id, site, rest]
                width += rest.fetch('leading') + rest.fetch('trailing') + self.class.positional_count(site, @graph.method_signatures[id]) if rest
                pending << site.caller_id
              else
                count = self.class.positional_count(site, @graph.method_signatures[id])
                (inputs[[id, count]] ||= []) << site
                (inputs[[id, nil]] ||= []) << site unless site.metadata.dig('arguments', 'complete')
              end
            end
          end
          propagate(edges, inputs, width)
        end

        def propagate(edges, inputs, width)
          seeds = inputs.map do |(id, count), sites|
            @sources << sites
            [id, count, @sources.length - 1]
          end
          edges.each_key do |id|
            @counts.fetch(id).each do |count, origins|
              origins.each { |origin| seeds << [id, count, origin] }
            end
          end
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
            next unless seen.add?([id, count, origin])

            (@counts.fetch(id)[count] ||= Set.new) << origin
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
