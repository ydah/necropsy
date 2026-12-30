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
          remaining = history&.length.to_i
          while remaining.positive?
            remaining -= 1
            width, change = history.fetch(remaining)
            index = input_before(index, width, change)
            next if index.is_a?(Integer)
            return index unless index&.key?('read')

            return if index.fetch('after') > remaining

            remaining = index.fetch('after')
            length = history.fetch(remaining).first
            read = index.fetch('read')
            return index['default'] unless (-length...length).cover?(read)

            index = read.negative? ? read + length : read
          end
          return unless index >= 0 && index < @size

          offset = from_end ? -@size - @rest.fetch('trailing') : @rest.fetch('leading')
          { 'position' => offset + index }
        end

        def size_after(width, change)
          return change.fetch('replace').size if change.key?('replace')
          return [width, change.fetch('store') + 1].max if change.key?('store')

          return width * change.fetch('repeat') if change.key?('repeat')
          return [width - (change['shift'] || change['pop']), 0].max if change['shift'] || change['pop']
          return width - 1 if change['delete_at'] && (-width...width).cover?(change['delete_at'])
          return [width, change.fetch('insert')].max + change.fetch('values').size if change.key?('insert')

          width + change['prepend']&.size.to_i + change['append']&.size.to_i
        end

        def input_before(index, width, change)
          return change.fetch('replace')[index] if change.key?('replace')

          return index % width if change['repeat']
          return width - index - 1 if change['reverse']
          return index + change['shift'] if change['shift']
          return (index + change['rotate!']) % width if change['rotate!']

          if (target = change['delete_at'])
            target += width if target.negative?
            return target.between?(0, index) ? index + 1 : index
          end
          if (target = change['insert'])
            target += width + 1 if target.negative?
            values = change.fetch('values')
            return values[index - target] if (target...(target + values.size)).cover?(index)

            index -= values.size if index >= target
            return index if index < width

            return
          end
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
