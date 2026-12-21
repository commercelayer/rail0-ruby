# frozen_string_literal: true

require_relative "query"

module Rail0
  module Resources
    # The account's event feed (GET /events, JWT, own account only): the events the
    # gateway announces — the webhook topics — as a list to POLL, whether or not a
    # webhook subscribes to them. Each item is the body a webhook delivery of that event
    # POSTs (+id+, +emitted_at+, +topic+, and +payment+ + +transaction+, +payout+ or
    # +payout_destination+), with the same +id+, so a consumer that uses both dedupes on it.
    #
    # How to poll: keep the +id+ of the last event handled and pass it as +after:+. Pages
    # are OLDEST FIRST. +meta[:next_cursor]+ is set when more are waiting (ask again at
    # once with it as +after:+); without it the consumer has caught up and asks again later
    # with the id of the last event it received.
    #
    # Events are kept 30 days and appear about two seconds after they happen. The subject
    # is read when the page is served, so it shows the row as it is now (nil if it no
    # longer exists).
    class Events
      include Query

      attr_reader :http

      def initialize(http)
        @http = http
        freeze
      end

      # List the account's events, oldest first.
      # @param after [String, nil] The id of the last event already handled (or the
      #   previous page's +meta[:next_cursor]+): the page starts right after it.
      # @param since [String, nil] Start from the events recorded at or after this time
      #   (ISO-8601) — for a first call that does not want the backlog.
      # @param topic [String, Array<String>, nil] Only these webhook topics (sent comma-separated).
      # @param per_page [Integer, nil] Items per page (capped at 100).
      # @return [Hash] { data: Array<Hash>, meta: { page:, per_page:, total:, total_pages:, links:,
      #   next_cursor: } }
      def list(after: nil, since: nil, topic: nil, per_page: nil)
        http.get_list("/events#{build_query(after: after, since: since, topic: topic, per_page: per_page)}")
      end
    end
  end
end
