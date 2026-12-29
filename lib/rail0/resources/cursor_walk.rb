# frozen_string_literal: true

require_relative "../unexpected_response_error"

module Rail0
  module Resources
    # Every row of a cursor-paged list, for the +list_all+ methods.
    module CursorWalk
      private

      # Yields each row to the block, or returns an Enumerator without one. Pages are fetched
      # as they are reached, so stopping early (+first(10)+, +break+) asks for no more.
      #
      # @param path [String] The list's path, for the error below.
      # @param start [String, nil] The first cursor.
      # @yieldparam cursor [String, nil] in +fetch+: the page to read.
      def walk_cursor(path, start, fetch, &block)
        return enum_for(:walk_cursor, path, start, fetch) unless block

        cursor = start
        loop_pages do
          page   = fetch.call(cursor)
          onward = page[:meta][:next_cursor]
          # The same page for ever, and its rows again each time.
          raise repeated_cursor(path) if onward && onward == cursor

          page[:data].each(&block)
          cursor = onward
        end
      end

      # +loop+ would swallow a StopIteration raised by the caller's block.
      def loop_pages
        nil while yield
      end

      def repeated_cursor(path)
        UnexpectedResponseError.new(status: 200, http_method: :get, path: path,
                                    reason: "the next cursor is the one just used")
      end

      # The filters of a payments or payouts walk. A page number is a different way of paging,
      # which the gateway refuses beside a cursor.
      def refuse_page!(filters)
        return unless filters.key?(:page)

        raise ArgumentError, "list_all walks every page by cursor: page: cannot be combined with it"
      end
    end
  end
end
