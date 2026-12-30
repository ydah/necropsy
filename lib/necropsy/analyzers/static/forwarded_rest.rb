# frozen_string_literal: true

module Necropsy
  module Analyzers
    module Static
      class ForwardedRest
        attr_reader :size_delta

        def initialize(rest, size)
          @rest = rest
          @size = size
          @size_delta = (size - 1) * rest.fetch('indices').size
          return unless rest['writes']

          @projections = {}
          rest.fetch('writes').each do |start, changes|
            width = size
            history = changes.map do |change|
              before = width
              width = size_after(before, change)
              [before, change]
            end
            @projections[start.to_i] = [width, history]
            @size_delta += width - size
          end
        end

        def input(index, from_end:)
          @rest.fetch('indices').each do |start|
            break if index < start

            width, history = @projections&.[](start)
            width ||= @size
            return original_input(index - start, history, from_end) if index < start + width

            index -= width - 1
          end
          index
        end

        private

        def original_input(index, history, from_end)
          history&.reverse_each do |width, change|
            index = input_before(index, width, change)
            return index unless index.is_a?(Integer)
          end
          return unless index >= 0 && index < @size

          offset = from_end ? -@size - @rest.fetch('trailing') : @rest.fetch('leading')
          { 'position' => offset + index }
        end

        def size_after(width, change)
          return change.fetch('replace').size if change.key?('replace')
          return [width, change.fetch('store') + 1].max if change.key?('store')

          width + Array(change['prepend']).size + Array(change['append']).size
        end

        def input_before(index, width, change)
          return change.fetch('replace')[index] if change.key?('replace')

          if (target = change['store'])
            target += width if target.negative?
            return change['value'] if index == target

            return index if index < width

            return
          end
          if (values = change['prepend'])
            return values[index] if index < values.size

            index -= values.size
          end
          index < width ? index : change.fetch('append')[index - width]
        end
      end
    end
  end
end
