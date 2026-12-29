# frozen_string_literal: true

require_relative "../amount"
require_relative "cursor_walk"
require_relative "query"
require_relative "settling"

module Rail0
  module Resources
    # Merchant payouts: an ERC-20 transfer of the wallet's balance to one of its
    # {PayoutDestinations} (JWT, merchant session; the destination's own wallet signs).
    #
    # Two-phase like the payment operations. {prepare} builds the unsigned EIP-1559
    # transaction — a +transfer(address,uint256)+ on the TOKEN contract — and answers the
    # pending payout with it in +unsigned_transaction+. Then either:
    #
    # - sign it offline and {submit} the raw bytes (the gateway broadcasts them) — or do
    #   both with {sign_and_submit}, which VERIFIES the transaction before signing; or
    # - broadcast it yourself (a wallet that signs and sends in one step) and report the
    #   hash with {submit_by_hash}.
    #
    # The payout then settles asynchronously: poll {get} until +status+ is +confirmed+ or
    # +failed+, or subscribe to the +payouts.confirmed+ / +payouts.failed+ webhooks.
    #
    # Amounts: +prepare+'s +amount+ is a HUMAN decimal ("250.00") or "all" (the balance
    # minus what the payout keeps back); the payout record's +amount+ is base units, with
    # +amount_formatted+ beside it, and +refund_reserve+ / +gas_reserve+ record what it kept
    # back (base units; nil for a proof).
    class Payouts
      include Query
      include CursorWalk
      include Settling

      # What a payout is for: "proof" (the small test transfer that verifies a
      # destination) or "payout" (the default).
      PURPOSES = %w[payout proof].freeze

      # A payout's statuses — the values {list}'s +status+ filter accepts.
      STATUSES = %w[pending submitted confirmed failed].freeze

      attr_reader :http

      def initialize(http)
        @http = http
        freeze
      end

      # List the account's payouts, newest first by default.
      # @param destination_id [String, nil] Only payouts to this destination (uuid).
      # @param wallet_id [String, nil] Only this wallet's payouts (uuid).
      # @param status [String, Array<String>, nil] One of {STATUSES}, or an Array matching
      #   ANY of them (sent comma-separated).
      # @param purpose [String, nil] One of {PURPOSES}.
      # @param created_from [String, nil] Only payouts created at/after this ISO-8601 time.
      # @param created_to [String, nil] Only payouts created at/before this ISO-8601 time.
      # @param sort [String, nil] Comma-separated sort fields; prefix with - for desc.
      # @param page [Integer, nil] Page number (1-based).
      # @param per_page [Integer, nil] Items per page (default 25, max 100).
      # @param after [String, nil] Cursor paging, as on {Payments#list}: the previous page's
      #   `meta[:next_cursor]`, or "" for the FIRST page (nil asks for page-number paging, which
      #   answers no cursor); no total, and not combinable with `page:` or another sort.
      #   {list_all} does the walking.
      # @return [Hash] { data: Array<Hash>, meta: { page:, per_page:, total:, total_pages:, links:,
      #   next_cursor: } }
      def list(destination_id: nil, wallet_id: nil, status: nil, purpose: nil, created_from: nil,
               created_to: nil, sort: nil, page: nil, per_page: nil, after: nil)
        query = build_query(destination_id: destination_id, wallet_id: wallet_id, status: status,
                            purpose: purpose, created_from: created_from, created_to: created_to,
                            sort: sort, page: page, per_page: per_page, after: after)
        http.get_list("/payouts#{query}")
      end

      # Every payout matching the filters, newest first, walking the pages by cursor.
      #
      #   client.payouts.list_all(status: "failed").each { |payout| puts payout[:error_code] }
      #
      # @param filters [Hash] The filters of {list}, +per_page:+ included (default 100 here).
      #   +page:+ raises ArgumentError.
      # @yieldparam payout [Hash]
      # @return [Enumerator] when no block is given; pages are fetched as they are reached.
      def list_all(per_page: 100, after: "", **filters, &block)
        refuse_page!(filters)
        walk_cursor("/payouts", after.to_s, ->(cursor) { list(per_page: per_page, after: cursor, **filters) }, &block)
      end

      # Prepare a transfer to a destination (POST /payouts/prepare): 201 with a new pending
      # payout, or 200 re-preparing the destination's unsigned pending one (one pending
      # payout per destination). Its +unsigned_transaction+ is what to sign.
      #
      # - +purpose: "proof"+ sends the gateway's proof amount, raised to the destination's
      #   +min_amount+ when that is higher; +amount+ is ignored. An unverified destination
      #   may receive the proof at most.
      # - +purpose: "payout"+ (the default) sends +amount+: a human decimal, or "all" for
      #   the balance minus what is kept back. Below the destination's +min_amount+ it is
      #   refused 422 +payout_below_minimum+.
      # - What a payout keeps back in the wallet is decided here, at payout time: the refund
      #   reserve (the refundable balance of payments still inside their refund window) and,
      #   on a chain whose gas is this very token (Arc's USDC), the gas reserve (gas for the
      #   refunds and captures the wallet still owes). Both are kept by default;
      #   +keep_refund_reserve: false+ / +keep_gas_reserve: false+ opts this payout out of one
      #   (a refund or capture after it may then fail for lack of funds). Payout purpose only;
      #   sent only when given. {PayoutDestinations#reserves} shows the figures beforehand.
      # - A payout that already holds a signed transaction cannot be re-prepared (409
      #   +payout_already_signed+): {resend} it, or let it settle.
      #
      # @param destination_id [String] Destination uuid.
      # @param purpose [String, nil] One of {PURPOSES}; the gateway defaults to "payout".
      # @param amount [String, nil] Human decimal or "all"; required for a payout.
      # @param keep_refund_reserve [Boolean, nil] +false+ opts out of keeping the refund
      #   reserve; the gateway defaults to +true+.
      # @param keep_gas_reserve [Boolean, nil] +false+ opts out of keeping the gas reserve;
      #   the gateway defaults to +true+.
      # @return [Hash] The pending payout.
      def prepare(destination_id:, purpose: nil, amount: nil, keep_refund_reserve: nil, keep_gas_reserve: nil)
        body = { destination_id: destination_id, purpose: purpose, amount: Amount.plain(amount),
                 keep_refund_reserve: keep_refund_reserve, keep_gas_reserve: keep_gas_reserve }.compact
        http.post("/payouts/prepare", body, key: :id)
      end

      # Read one payout.
      # @param id [String] Payout uuid.
      # @return [Hash]
      def get(id)
        http.get("/payouts/#{segment(id)}", key: :id)
      end

      # Wait for a payout to settle: reads it every +interval+ seconds until its +status+ is
      # +confirmed+ or +failed+, and returns
      # it. The first read is immediate.
      #
      # It says nothing about SUCCESS: read +status+, and +error_code+ on a failed one.
      #
      # A read that fails for the network, a 429 (its Retry-After is honored) or a 5xx is tried
      # again until the deadline; any other error is raised at once. A read already under way
      # at the deadline runs to the client's own +timeout+.
      # @param id [String] Payout uuid.
      # @param timeout [Numeric] Seconds to wait in all.
      # @param interval [Numeric] Seconds between reads, greater than 0.
      # @return [Hash] The payout, as {get} answers it.
      # @raise [Rail0::WaitTimeoutError] at the deadline, carrying the +id+ and the +last+ record
      #   read. The operation may still complete.
      def wait_until_settled(id, timeout: 300, interval: 3)
        poll_until_settled("payout", id, "/payouts/#{segment(id)}",
                           timeout: timeout, interval: interval,
                           settled: ->(payout) { %w[confirmed failed].include?(payout[:status]) })
      end

      # The payout's audit trail, newest first.
      # @param id [String] Payout uuid.
      # @param page [Integer, nil] Page number (1-based).
      # @param per_page [Integer, nil] Items per page (default 25, max 100).
      # @return [Hash] { data: Array<Hash>, meta: { ... } }
      def events(id, page: nil, per_page: nil)
        http.get_list("/payouts/#{segment(id)}/events#{build_query(page: page, per_page: per_page)}")
      end

      # Submit the signed transfer; the gateway stores it, then broadcasts it (HTTP 202,
      # now +submitted+). A node refusal answers 502 and leaves the payout +pending+ with
      # its signature: {resend} it. Prefer {sign_and_submit}, which verifies before signing.
      # @param id [String] Payout uuid.
      # @param params [Hash] { signed_transaction: "0x…" }.
      # @return [Hash] The payout.
      def submit(id, params)
        http.post("/payouts/#{segment(id)}/submit", params, key: :id)
      end

      # Verify, sign and submit a prepared payout in one call.
      #
      # {Rail0::Signing.sign_payout} first holds the +unsigned_transaction+ to the payout —
      # +to+ the token, value 0, the payout's chain, calldata exactly
      # +transfer(destination address, payout amount)+, nothing trailing — and, when given,
      # to the registered +destination:+ and to the +amount:+ you asked prepare for (scaled
      # by +decimals:+). Anything else raises {Rail0::TxVerify::RefusedSignature} and
      # nothing is signed or sent. Then {submit}.
      #
      #   destination = client.payout_destinations.get(destination_id)
      #   payout = client.payouts.prepare(destination_id: destination_id, amount: "250.00")
      #   client.payouts.sign_and_submit(payout, MERCHANT_PRIVATE_KEY, destination: destination,
      #                                  amount: "250.00", decimals: 6)
      #
      # Needs the optional +eth+ gem (loaded here, not by +require "rail0"+).
      #
      # @param payout [Hash] The prepared payout (from {prepare} or {get}).
      # @param private_key [String, Eth::Key] The destination wallet's key.
      # @param destination [Hash, nil] The destination the payout must be for.
      # @param amount [String, nil] The human decimal passed to prepare (not "all").
      # @param decimals [Integer, nil] The token's decimals, required with +amount:+.
      # @param max_fee_wei [Integer, String, nil] Refuse a transaction whose network fee could
      #   exceed this (see {Rail0::Signing.sign_transaction}).
      # @return [Hash] The payout, now +submitted+.
      def sign_and_submit(payout, private_key, destination: nil, amount: nil, decimals: nil, max_fee_wei: nil)
        require_relative "../signing"

        raw = Rail0::Signing.sign_payout(payout, private_key, destination: destination,
                                                              amount: amount, decimals: decimals,
                                                              max_fee_wei: max_fee_wei)
        submit(payout[:id] || payout["id"], { signed_transaction: raw })
      end

      # Re-broadcast the signed transaction a {submit} stored (no body): the same bytes, so
      # the same nonce and hash. For a submit whose broadcast was refused or went
      # unanswered (422 +payout_not_signed+ when there is nothing to resend).
      # @param id [String] Payout uuid.
      # @return [Hash] The payout.
      def resend(id)
        http.post("/payouts/#{segment(id)}/resend", key: :id)
      end

      # Cancel an UNSIGNED pending payout: it becomes +failed+ with +error_code+ "cancelled"
      # and the destination is free for a new prepare. A signed one is refused 409
      # +payout_already_signed+ — its transaction may still be mined.
      # @param id [String] Payout uuid.
      # @return [Hash] The payout.
      def cancel(id)
        http.post("/payouts/#{segment(id)}/cancel", key: :id)
      end

      # Report a transfer the wallet broadcast itself, by hash (POST /payouts/{id}/submitted,
      # HTTP 202). The hash must be THIS transfer — from the wallet, on the token, this amount
      # to this destination — or 422 +foreign_transfer_hash+. Also accepts a LATE hash on a
      # payout that failed +submission_timeout+ or +dropped+.
      # @param id [String] Payout uuid.
      # @param params [Hash] { transaction_hash: "0x…" }.
      # @return [Hash] The payout, now +submitted+.
      def submit_by_hash(id, params)
        http.post("/payouts/#{segment(id)}/submitted", params, key: :id)
      end
    end
  end
end
