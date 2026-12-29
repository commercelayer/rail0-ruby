# frozen_string_literal: true

require_relative "query"

module Rail0
  module Resources
    # Account-scoped payment analytics (requires JWT — a buyer's account-less token is
    # refused with `account_required`). Every endpoint takes the same filters, so the
    # three views answer one question at different resolutions: a total, a series over
    # time, a split by dimension.
    #
    # Money is never summed across units, and each view obeys that differently: `summary`
    # and `breakdown` GROUP by (token, chain) and always report volume, while `timeseries`
    # can only carry volume when a query pins both `token` and `chain_id` — a bucket is one
    # number, so it has nowhere to keep two tokens apart. Gas follows the same rule per
    # chain: it is denominated in the chain's native token, so it is reported per chain and
    # never totalled.
    #
    # Figures cover every wallet of the account unless `payee` pins one of them.
    #
    # These methods return the parsed JSON as-is, so the keys documented below are the
    # contract this SDK offers — there is no typed wrapper standing between them and the
    # gateway.
    class Analytics
      include Query

      FILTERS = %i[mode status token chain_id from to payee].freeze

      attr_reader :http

      def initialize(http)
        @http = http
        freeze
      end

      # Totals for the account's payments.
      # @param mode [String, nil] "authorize" or "charge".
      # @param status [String, nil] A payment status, e.g. "captured".
      # @param token [String, nil] Token address (0x…).
      # @param chain_id [Integer, nil] Chain ID. Pass nil or 0 for all chains.
      # @param from [String, nil] ISO-8601 — payments created at/after this time.
      # @param to [String, nil] ISO-8601 — payments created at/before this time.
      # @param payee [String, nil] One of the account's wallet addresses (0x…) — scopes the
      #   figures to that wallet instead of all the account's wallets. The gateway refuses an
      #   address the account does not own (403) and a malformed one (400). Accepted by all
      #   three views.
      # @return [Hash] the headline KPIs:
      #   * `orders`, `disputed` — counts.
      #   * `refund_rate`, `dispute_rate` — fractions in [0,1], per ORDER.
      #   * `failed_rate` — per resolved TRANSACTION, not per order: one order can carry
      #     several attempts, and a retried capture that eventually confirms is what this
      #     surfaces.
      #   * `by_status` — status => count, for the statuses present.
      #   * `volume` — one row per (token, chain) with base-unit integer strings: `gross`
      #     authorized, `settled` held by the payee net of refunds, `escrowed` still in
      #     escrow, and gross `captured`/`refunded` from the confirmed transactions. The
      #     first two say where the money IS, the last two what HAPPENED.
      #   * `failures` — why the merchant's transactions failed, commonest first: one row of
      #     `code` (the same catalogue an error body uses, or "unknown") and `transactions`.
      #     `failed_rate` says how much fails; this says what to act on — a revert is a state
      #     problem (an amount above the residual, a closed window) while a rejection that
      #     never reached the chain is a wallet problem (no gas money, a used nonce).
      #   * `gas` — one row per CHAIN, in that chain's NATIVE token (`decimals` 18, never
      #     the payment token): `spent` on confirmed transactions, `wasted` burned by
      #     on-chain reverts, `confirmed`/`failed` counts, and `orders` — the payments
      #     behind the figures, which is the denominator for the average cost of an order.
      #     Never sum across chains: Base ETH and Polygon POL are different currencies. Each
      #     row also carries `confirmation_secs`: mean seconds from broadcast to confirmation
      #     on that chain, weighted by its confirmations, and nil when none confirmed — not
      #     0, which would read as instant. Per chain, because a chain that wants 60
      #     confirmations and one that wants 4 are not comparable.
      #   * `gas_by_status`, `gas_by_operation` — those same rows regrouped, each carrying
      #     a `key` (the status / the operation). Every cut adds back up to its chain's
      #     `gas` row. `orders` is null on the operation cut, since one order spans several
      #     operations. The status cut is a SNAPSHOT: status moves, so an authorize's gas
      #     sits under "authorized" until the payment is captured and then under
      #     "captured".
      #
      #   Gas covers only the operations the merchant broadcasts — dispute/close_dispute
      #   are the buyer's cost on-chain and release records no sender, so both are out.
      def summary(**filters)
        http.get("/analytics/summary#{build_query(**only_filters(filters))}")
      end

      # The account's payment count per time bucket, oldest first.
      # @param interval [String, nil] "day" (default), "week" or "month". Anything else is
      #   rejected by the gateway — there is no hourly bucket.
      # @return [Array<Hash>] `bucket` (ISO-8601 start), `orders`, and `volume` — a
      #   base-unit string only when BOTH token and chain_id are filtered, else null.
      def timeseries(interval: nil, **filters)
        http.get("/analytics/timeseries#{build_query(**only_filters(filters), interval: interval)}", expect: :array)
      end

      # The account's payments aggregated by one dimension.
      # @param by [String] Required — "token", "chain", "mode", "status" or "operation".
      # @return [Array<Hash>] one row per group: `key` (the dimension value) and `orders`.
      #   token/chain rows also carry `token`, `chain_id`, `decimals` and `volume`;
      #   mode/status rows leave those null, since summing money across tokens would add
      #   different currencies. An `operation` row groups the merchant's own CONFIRMED
      #   transactions rather than payments, so it reports both counts: `transactions` is how
      #   often the operation ran — a partial capture runs several times on one order — and
      #   `orders` is how many orders it touched.
      def breakdown(by:, **filters)
        raise ArgumentError, "by is required (token, chain, mode, status or operation)" if by.nil? || by.to_s.empty?

        http.get("/analytics/breakdown#{build_query(**only_filters(filters), by: by)}", expect: :array)
      end

      private

      # A filter that does not exist is refused, as every other list does: dropping it
      # returned figures for the whole account as if they had been narrowed.
      def only_filters(filters)
        unknown = filters.keys - FILTERS
        unless unknown.empty?
          raise ArgumentError, "unknown filter#{'s' if unknown.size > 1}: #{unknown.join(', ')} " \
                               "(accepted: #{FILTERS.join(', ')})"
        end

        filters[:chain_id] == 0 ? filters.merge(chain_id: nil) : filters
      end
    end
  end
end
