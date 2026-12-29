# frozen_string_literal: true

require_relative "../amount"
require_relative "cursor_walk"
require_relative "query"
require_relative "settling"

module Rail0
  module Resources
    # Payment lifecycle operations.
    #
    # Every on-chain operation is two-phase: a +*_prepare+ call returns an unsigned
    # EIP-1559 transaction (sign it locally with {Rail0::Signing.sign_transaction}),
    # then the matching submit call broadcasts the signed raw tx (HTTP 202, async —
    # poll {get} until the status settles). Wallets that sign and broadcast in one
    # step (e.g. MetaMask) skip the local signer and report the hash via
    # {submit_by_hash} instead.
    class Payments
      # The default of {update}'s keywords: "not passed", told apart from an explicit +nil+
      # (which is sent, as JSON null, and clears the field).
      UNSET = Object.new.freeze
      private_constant :UNSET

      include Query
      include CursorWalk
      include Settling

      # Operations accepted by the prepare/submit endpoints.
      OPERATIONS = %w[authorize capture charge void release refund].freeze

      # Every operation a transaction row can carry — a superset of {OPERATIONS}, since
      # dispute/close_dispute have routes of their own. The values the `operation`
      # filters on {list} and {transactions} accept.
      TRANSACTION_OPERATIONS = (OPERATIONS + %w[dispute close_dispute]).freeze

      attr_reader :http

      def initialize(http)
        @http = http
        freeze
      end

      # List payments for the authenticated wallet (requires JWT). Returns
      # payments where the caller is the payer or payee — or, with `scope: "all"`
      # (admin only), every payment on the gateway.
      # @param status [String, Array<String>, nil] Filter by payment status: one state, or
      #   an Array matching ANY of them (sent comma-separated, `status=authorized,expired`).
      #   An unknown value is 400 `validation_failed` naming it.
      # @param mode [String, nil] Filter by mode ("authorize" or "charge").
      # @param payer [String, nil] Filter by payer address.
      # @param payee [String, nil] Filter by payee address.
      # @param token [String, nil] Filter by token contract address.
      # @param rail0_id [String, nil] Filter by the logical on-chain payment id (0x…).
      # @param chain_id [Integer, nil] Filter by the payment's chain.
      # @param disputed [Boolean, nil] Filter by whether an open dispute exists.
      # @param operation [String, nil] Only payments carrying at least one transaction with
      #   this operation (see {TRANSACTION_OPERATIONS}).
      # @param min_amount [String, nil] Minimum amount in token BASE UNITS (inclusive).
      # @param max_amount [String, nil] Maximum amount in token BASE UNITS (inclusive).
      #   These two really are base units — the filter runs against the stored column.
      #   Amounts you SEND (create, capture, refund) are human decimals instead, which
      #   the gateway scales by the token's decimals. The two units coexist in the API.
      # @param created_from [String, nil] Only payments created at/after this ISO-8601 time.
      # @param created_to [String, nil] Only payments created at/before this ISO-8601 time.
      # @param scope [String, nil] "mine" (the default): the authenticated wallet's payments.
      #   "all": every payment on the gateway — the operator's cross-account list on the
      #   same call, admin session required (403 otherwise, never silently narrowed to your
      #   own). The three filters below exist only there and are ignored without it.
      # @param account_id [String, nil] scope "all" only: payments whose payee is one of
      #   this account's wallets.
      # @param has_error [Boolean, nil] scope "all" only: true = payments carrying a
      #   `last_error_code`, false = none.
      # @param expiring_within [Integer, nil] scope "all" only: `authorized` payments whose
      #   `authorization_expiry` falls within this many SECONDS from now (1..90 days).
      # @param reference [String, nil] Only payments with this reference — the payment's
      #   identifier in the merchant's own system (exact match).
      # @param reference_origin [String, nil] Only payments whose reference comes from this
      #   system (case-insensitive).
      # @param sort [String, nil] Comma-separated sort fields; prefix with - for desc.
      # @param page [Integer, nil] Page number (1-based; 1..1,000,000, 400 outside).
      # @param per_page [Integer, nil] Items per page (max 100).
      # @param after [String, nil] Cursor paging: the previous page's `meta[:next_cursor]`.
      #   Walks newest first at a constant cost per page, with no total (`total` reads 0);
      #   `page:` and any `sort:` other than "-created_at" beside it are 422 `invalid_cursor`.
      #   Pass "" for the FIRST page (nil asks for page-number paging, which answers no cursor)
      #   and follow `next_cursor` until nil. {list_all} does that walking.
      # @return [Hash] { data: Array<Hash>, meta: { page:, per_page:, total:, total_pages:, links:,
      #   next_cursor: } }. Each row
      #   carries, besides the payment fields, `chain_id`, `decimals` (Integer, or nil when
      #   the gateway can't resolve the token — fall back to {Tokens#list} then) to render the
      #   base-unit amounts without a token lookup, and `in_flight` (Boolean: a transaction is
      #   `submitting`, `submitted`, or `pending` holding its signed transaction — disable
      #   further actions on the row while true).
      def list(status: nil, mode: nil, payer: nil, payee: nil, token: nil, rail0_id: nil,
               chain_id: nil, disputed: nil, operation: nil, min_amount: nil, max_amount: nil,
               created_from: nil, created_to: nil, scope: nil, account_id: nil, has_error: nil,
               expiring_within: nil, reference: nil, reference_origin: nil, sort: nil, page: nil,
               per_page: nil, after: nil)
        query = build_query(status: status, mode: mode, payer: payer, payee: payee, token: token,
                            rail0_id: rail0_id, reference: reference, reference_origin: reference_origin,
                            chain_id: chain_id, disputed: disputed,
                            operation: operation,
                            min_amount: min_amount, max_amount: max_amount,
                            created_from: created_from, created_to: created_to,
                            scope: scope, account_id: account_id, has_error: has_error,
                            expiring_within: expiring_within,
                            sort: sort, page: page, per_page: per_page, after: after)
        http.get_list("/payments#{query}")
      end

      # Every payment matching the filters, newest first, walking the pages by cursor.
      #
      #   client.payments.list_all(status: "authorized").each { |payment| puts payment[:rail0_id] }
      #   client.payments.list_all.first(10)   # one page fetched, no more
      #
      # @param filters [Hash] The filters of {list}, +per_page:+ included (default 100 here).
      #   +page:+ raises ArgumentError.
      # @yieldparam payment [Hash]
      # @return [Enumerator] when no block is given; pages are fetched as they are reached.
      def list_all(per_page: 100, after: "", **filters, &block)
        refuse_page!(filters)
        walk_cursor("/payments", after.to_s, ->(cursor) { list(per_page: per_page, after: cursor, **filters) }, &block)
      end

      # Create a payment. Returns the record — when still unsigned it embeds the
      # EIP-3009 +signing_payload+ for the payer to sign.
      #
      # Pass +idempotency_key+ to make the request replay-safe: a repeated call
      # with the same key returns the existing payment (HTTP 200) instead of
      # creating a new one.
      #
      # Accepts either a params Hash or keyword fields:
      #   create(chain_id: 84532, mode: "authorize", amount: "100.00", token: "0x…", payer: "0x…", payee: "0x…")
      #   create({ chain_id: 84532, ... }, idempotency_key: "order-42")
      #
      # @param params [Hash, nil] chain_id, mode, amount, token, payer, payee, description (opt),
      #   metadata (opt), reference (opt — the payment's identifier in the merchant's own
      #   system, max 128 characters, not unique, an idempotency term), reference_origin (opt
      #   — which system: a lowercase slug, e.g. "commercelayer"; needs a reference).
      # @param idempotency_key [String, nil] Optional Idempotency-Key header value.
      # @param fields [Hash] Field keywords, used when +params+ is omitted.
      # @return [Hash]
      def create(params = nil, idempotency_key: nil, **fields)
        body    = Amount.plain_in(params || fields)
        headers = idempotency_key ? { "Idempotency-Key" => idempotency_key } : {}
        http.post("/payments", body, headers: headers, key: :id)
      end

      # Fetch current payment state (DB status + live on-chain amounts + transactions).
      # @param id [String] Payment UUID or rail0_id.
      # @return [Hash] The payment with its embedded transactions, including `decimals`
      #   (Integer or nil — divide `amount`, `capturable_amount` and `refundable_amount` by
      #   10**decimals to render them) and `in_flight` (Boolean — see {list}).
      def get(id)
        http.get("/payments/#{segment(id)}", key: :id)
      end

      # Wait for a payment to settle: reads it every +interval+ seconds until +in_flight+ is false, and returns
      # it. The first read is immediate.
      #
      # It says nothing about SUCCESS: a failed operation leaves +status+ where it was and
      # sets +last_error_code+. Read both.
      #
      # A read that fails for the network, a 429 (its Retry-After is honored) or a 5xx is tried
      # again until the deadline; any other error is raised at once. A read already under way
      # at the deadline runs to the client's own +timeout+.
      # @param id [String] Payment UUID or rail0_id.
      # @param timeout [Numeric] Seconds to wait in all.
      # @param interval [Numeric] Seconds between reads, greater than 0.
      # @return [Hash] The payment, as {get} answers it.
      # @raise [Rail0::WaitTimeoutError] at the deadline, carrying the +id+ and the +last+ record
      #   read. The operation may still complete.
      def wait_until_settled(id, timeout: 300, interval: 3)
        # `== false`, not falsy: a missing in_flight says nothing, least of all "settled".
        poll_until_settled("payment", id, "/payments/#{segment(id)}",
                           timeout: timeout, interval: interval,
                           settled: ->(payment) { payment[:in_flight] == false })
      end

      # Set or clear a payment's off-chain fields (PATCH /payments/{id}).
      #
      # Off-chain metadata, so it can change at any status, settled payments included. Only
      # a participant (the payer or the payee) may call it — a non-participant gets the same
      # 404 as an unknown id, and a deactivated caller wallet a 403 `wallet_deactivated`.
      #
      # Only the keywords you PASS are sent, and at least one is required (ArgumentError
      # first, rather than the gateway's 400). +nil+ or +""+ clears a field.
      #
      # - +description:+ either party, max 255 characters (422 over).
      # - +merchant_note:+ the PAYEE's internal note, max 2000 characters — never shown to
      #   the payer, not in webhooks.
      # - +reference:+ / +reference_origin:+ the payment's identifier in the merchant's own
      #   system and which system; the payee corrects them, and clearing the reference
      #   clears its origin.
      #
      # The last three are the payee's: the payer gets 403 `not_the_payee`.
      #
      # @param id [String] Payment UUID or rail0_id.
      # @return [Hash] The updated payment, the same shape {get} returns.
      # @raise [ArgumentError] when no field is given.
      def update(id, description: UNSET, merchant_note: UNSET, reference: UNSET, reference_origin: UNSET)
        body = { description: description, merchant_note: merchant_note, reference: reference,
                 reference_origin: reference_origin }.reject { |_, v| v.equal?(UNSET) }
        if body.empty?
          raise ArgumentError,
                "at least one of description, merchant_note, reference or reference_origin is required"
        end

        http.patch("/payments/#{segment(id)}", body, key: :id)
      end

      # List on-chain transactions for a payment.
      # @param id [String] Payment UUID or rail0_id.
      # @param operation [String, nil] Filter by operation (see {TRANSACTION_OPERATIONS} —
      #   dispute and close_dispute included).
      # @param status [String, Array<String>, nil] Filter by transaction status: one, or an
      #   Array matching any of them (`%w[submitting submitted]` = on its way to the chain).
      # @param sort [String, nil] Comma-separated sort fields; prefix with - for desc.
      # @param page [Integer, nil] Page number (1-based; 1..1,000,000, 400 outside).
      # @param per_page [Integer, nil] Items per page (max 100).
      # @return [Hash] { data: Array<Hash>, meta: { page:, per_page:, total: } }
      def transactions(id, operation: nil, status: nil, sort: nil, page: nil, per_page: nil)
        query = build_query(operation: operation, status: status, sort: sort, page: page, per_page: per_page)
        http.get_list("/payments/#{segment(id)}/transactions#{query}")
      end

      # Fetch ONE of a payment's transactions
      # (GET /payments/{id}/transactions/{transaction_id}).
      #
      # The lookup for an action id: anything handed a transaction id when an
      # operation was accepted resolves it directly, instead of fetching the payment
      # and scanning its transactions for an id it already holds. Readable by either
      # participant; an unknown, malformed or foreign id all answer 404 alike.
      # (rail0-gateway#330)
      #
      # @param id [String] Payment UUID or rail0_id.
      # @param transaction_id [String] Transaction UUID.
      # @return [Hash]
      def get_transaction(id, transaction_id)
        http.get("/payments/#{segment(id)}/transactions/#{segment(transaction_id)}", key: :id)
      end

      # Re-enqueue a stuck broadcast
      # (POST /payments/{id}/transactions/{transaction_id}/redrive).
      #
      # For the one shape a retry can fix: a transaction that is `pending` and whose
      # SIGNED bytes the gateway already holds — prepared and signed, never landed on the
      # chain (a worker that died between the two, a queue drained by hand). Nothing about
      # the payment changes; the same bytes go back to the broadcaster.
      #
      # Offer this on the transaction's `redrivable` flag, which is the same predicate the
      # gateway guards the route with — not on `status == "pending"`. A pending row holding
      # no signed transaction is NOT redrivable, and there the next step is submitting the
      # signature, not retrying a send that never happened.
      #
      # The transaction id is resolved THROUGH the payment, so one belonging to another
      # payment answers 404 rather than redriving someone else's row. Payee-gated, like
      # the other operation writes — or an operator session on any payment, which the
      # gateway records in its audit log as transaction.redrive.
      #
      # @param id [String] Payment UUID or rail0_id.
      # @param transaction_id [String] The transaction row to redrive.
      # @return [Hash] The transaction, re-enqueued.
      def redrive(id, transaction_id)
        http.post("/payments/#{segment(id)}/transactions/#{segment(transaction_id)}/redrive", {}, key: :id)
      end

      # Submit the payer's EIP-712 signature (PUT /payments/{id}/sign).
      # @param id [String] Payment UUID or rail0_id.
      # @param params [Hash] { signature: "0x…" } (65-byte 0x-prefixed hex).
      # @return [Hash]
      def sign(id, params)
        http.put("/payments/#{segment(id)}/sign", params, key: :id)
      end

      # List a payment's dispute open/close history.
      # @param id [String] Payment UUID or rail0_id.
      # @param status [String, nil] Filter by dispute status ("open" or "closed").
      # @param sort [String, nil] Comma-separated sort fields; prefix with - for desc.
      # @param page [Integer, nil] Page number (1-based; 1..1,000,000, 400 outside).
      # @param per_page [Integer, nil] Items per page (max 100).
      # @return [Hash] { data: Array<Hash>, meta: { page:, per_page:, total: } }
      def disputes(id, status: nil, sort: nil, page: nil, per_page: nil)
        query = build_query(status: status, sort: sort, page: page, per_page: per_page)
        http.get_list("/payments/#{segment(id)}/disputes#{query}")
      end

      # Build the unsigned transaction for an operation
      # (POST /payments/{id}/{op}/prepare). +body+ carries operation-specific
      # fields: amount (capture, refund), signature (refund phase-2), from
      # (release). On the refund prepare, omitting the signature returns the
      # EIP-3009 signing payload (refund phase-1) instead of an unsigned tx.
      # @param id [String] Payment UUID or rail0_id.
      # @param operation [String] One of {OPERATIONS}.
      # @param body [Hash, nil] Operation-specific fields.
      # @return [Hash]
      # Pass +idempotency_key+ to make a repeat safe. Without one, a retry that
      # arrives AFTER the first transaction was signed and broadcast opens a SECOND
      # one — right for a genuine sequential partial capture, wrong for a retry, and
      # nothing but the caller can tell those apart. Replaying a key returns the
      # transaction the first call created (HTTP 200 rather than 201); the same key
      # with different terms is refused 422 +idempotency_key_reused+. Scoped to this
      # payment. (rail0-gateway#331)
      def prepare(id, operation, body = nil, idempotency_key: nil)
        body = Amount.plain_in(body)
        http.post("/payments/#{segment(id)}/#{segment(operation)}/prepare", body,
                  headers: idempotency_headers(idempotency_key), key: prepare_key(operation, body))
      end

      # Broadcast a signed transaction for an operation (POST /payments/{id}/{op}); HTTP 202.
      # @param id [String] Payment UUID or rail0_id.
      # @param operation [String] One of {OPERATIONS}.
      # @param params [Hash] { signed_transaction: "0x…" }.
      # @return [Hash]
      def submit(id, operation, params)
        http.post("/payments/#{segment(id)}/#{segment(operation)}", params, key: :id)
      end

      # Record a transaction the caller broadcast themselves (MetaMask/wallet flow)
      # for an operation (POST /payments/{id}/{op}/submitted); HTTP 202.
      # @param id [String] Payment UUID or rail0_id.
      # @param operation [String] One of {OPERATIONS}.
      # @param params [Hash] { transaction_hash: "0x…" }.
      # @return [Hash]
      def submit_by_hash(id, operation, params)
        http.post("/payments/#{segment(id)}/#{segment(operation)}/submitted", params, key: :id)
      end

      # Phase 1 — build the unsigned authorize() transaction (escrow hold).
      def authorize_prepare(id, idempotency_key: nil)
        prepare(id, "authorize", nil, idempotency_key: idempotency_key)
      end

      # Phase 2 — submit the signed authorize transaction.
      def authorize(id, params)
        submit(id, "authorize", params)
      end

      # Phase 1 — build the unsigned charge() transaction (one-shot authorize+capture).
      def charge_prepare(id, idempotency_key: nil)
        prepare(id, "charge", nil, idempotency_key: idempotency_key)
      end

      # Phase 2 — submit the signed charge transaction.
      def charge(id, params)
        submit(id, "charge", params)
      end

      # Phase 1 — build the unsigned capture() transaction. +amount+ is required.
      def capture_prepare(id, amount, idempotency_key: nil)
        prepare(id, "capture", { amount: amount }, idempotency_key: idempotency_key)
      end

      # Phase 2 — submit the signed capture transaction.
      def capture(id, params)
        submit(id, "capture", params)
      end

      # Phase 1 — build the unsigned void() transaction. Valid only while nothing
      # has been captured yet; after any capture the contract reverts AlreadyCaptured
      # (use {release_prepare} to return the uncaptured remainder instead).
      def void_prepare(id, idempotency_key: nil)
        prepare(id, "void", nil, idempotency_key: idempotency_key)
      end

      # Phase 2 — submit the signed void transaction.
      def void(id, params)
        submit(id, "void", params)
      end

      # Phase 1 — build the unsigned release() transaction for +from+, whose nonce it
      # carries. +from+ must be the payment's payer or payee (the gateway answers 422
      # release_submitter_not_a_party otherwise); omitted, it is the signed-in caller.
      # Returns uncaptured escrow to the payer.
      def release_prepare(id, from: nil, idempotency_key: nil)
        prepare(id, "release", from ? { from: from } : {}, idempotency_key: idempotency_key)
      end

      # Phase 2 — submit the signed release transaction.
      def release(id, params)
        submit(id, "release", params)
      end

      # Two-phase EIP-3009 refund.
      # Phase 1: pass only +amount+ → returns a signing payload for the payee to sign.
      # Phase 2: pass +amount+ and +signature+ → returns the unsigned refund tx.
      # +reason+ and +note+ are optional, off-chain and not signed; the gateway validates
      # them on both phases but STORES them on phase 2 (the call with +signature+), so send
      # them there. The refund transaction reads them back as +refund_reason+,
      # +refund_reason_description+ and +refund_note+.
      # @param id [String] Payment UUID or rail0_id.
      # @param amount [String] Amount to refund, as a human decimal (e.g. "20.00").
      # @param signature [String, nil] Payee's EIP-3009 signature (0x…), phase 2 only.
      # @param reason [String, Symbol, nil] A refund-reason code: requested_by_customer,
      #   order_cancelled, returned, out_of_stock, duplicate, fraudulent, other (anything
      #   else is 422 unknown_refund_reason).
      # @param note [String, nil] A short note to the payer, at most 255 characters
      #   (422 invalid_refund_note beyond).
      # @return [Hash]
      def refund_prepare(id, amount:, signature: nil, reason: nil, note: nil, idempotency_key: nil)
        body = { amount: amount }
        body[:signature] = signature unless signature.nil?
        body[:reason]    = reason.to_s unless reason.nil?
        body[:note]      = note unless note.nil?
        prepare(id, "refund", body, idempotency_key: idempotency_key)
      end

      # Phase 2 — submit the signed refund transaction.
      def refund(id, params)
        submit(id, "refund", params)
      end

      # Phase 1 — build the unsigned dispute() transaction (payer only).
      #
      # +reason+ is optional (rail0-gateway#382). Omitted (nil) or blank, it is left
      # out of the request and the dispute is opened with no reason: the calldata
      # carries the zero bytes32 (which the gateway also accepts explicitly), read back
      # as "No reason given". When given it must be a code from
      # {Rail0::DisputeReasons::OPEN} (e.g. "not_received" or :not_received) or exactly
      # that code's bytes32; the gateway refuses anything else 422
      # +unknown_dispute_reason+ — the close/system codes included — so it is the
      # authority; the SDK sends the value as given rather than second-guessing a
      # dictionary it may lag behind.
      # @param id [String] Payment UUID or rail0_id.
      # @param reason [String, Symbol, nil] A DisputeOpenReason code, or its bytes32 (0x…); nil for none.
      # @return [Hash]
      def dispute_prepare(id, reason: nil, idempotency_key: nil)
        prepare_dispute("dispute/prepare", id, reason, idempotency_key: idempotency_key)
      end

      # Phase 2 — submit the signed dispute transaction (payer only).
      # @param id [String] Payment UUID or rail0_id.
      # @param params [Hash] { signed_transaction: "0x…" }.
      # @return [Hash]
      def dispute(id, params)
        http.post("/payments/#{segment(id)}/dispute", params, key: :id)
      end

      # Phase 1 — build the unsigned closeDispute() transaction (payer only).
      #
      # +reason+ is optional, as for {#dispute_prepare}: omitted or blank closes with
      # no reason (the zero bytes32, "No reason given"). When given it must be a code
      # from {Rail0::DisputeReasons::CLOSE} (e.g. "withdrawn") or exactly that code's
      # bytes32. +full_refund+ ({Rail0::DisputeReasons::SYSTEM}) is recorded by the
      # protocol itself and, like any other value, is refused 422
      # +unknown_dispute_reason+.
      # @param id [String] Payment UUID or rail0_id.
      # @param reason [String, Symbol, nil] A DisputeCloseReason code, or its bytes32 (0x…); nil for none.
      # @return [Hash]
      def close_dispute_prepare(id, reason: nil, idempotency_key: nil)
        prepare_dispute("dispute/close/prepare", id, reason, idempotency_key: idempotency_key)
      end

      # Phase 2 — submit the signed close-dispute transaction (payer only).
      # @param id [String] Payment UUID or rail0_id.
      # @param params [Hash] { signed_transaction: "0x…" }.
      # @return [Hash]
      def close_dispute(id, params)
        http.post("/payments/#{segment(id)}/dispute/close", params, key: :id)
      end

      # The payer's counterpart to {#submit_by_hash}, which covers only the operations
      # under /payments/{id}/{operation}/submitted — the two dispute paths are not shaped
      # that way (`dispute/close` is two segments), so they need their own methods. Both
      # exist in rail0-go and rail0-ts; without them a Ruby caller signing with a wallet
      # that broadcasts on its own (MetaMask) could open and close disputes with a raw
      # signed transaction, but never report one it had already sent. (#19)
      #
      # Payer-only, and the payer authenticates account-less via SIWE: a bare hash
      # carries no signature, so the session is what proves who is reporting it.

      # Report an already-broadcast dispute transaction by hash (payer only); HTTP 202.
      # @param id [String] Payment UUID or rail0_id.
      # @param params [Hash] { transaction_hash: "0x…" }.
      # @return [Hash]
      def dispute_submit_by_hash(id, params)
        http.post("/payments/#{segment(id)}/dispute/submitted", params, key: :id)
      end

      # Report an already-broadcast close-dispute transaction by hash (payer only); HTTP 202.
      # @param id [String] Payment UUID or rail0_id.
      # @param params [Hash] { transaction_hash: "0x…" }.
      # @return [Hash]
      def close_dispute_submit_by_hash(id, params)
        http.post("/payments/#{segment(id)}/dispute/close/submitted", params, key: :id)
      end

      private

      # +path+ is one of this class's own literals ("dispute/prepare",
      # "dispute/close/prepare"), never caller input, so it is interpolated as-is:
      # its `/` is meant to separate segments. Only +id+ goes through {#segment}.
      # A nil or blank +reason+ is left out of the body (no reason); anything else is
      # sent as given, stripped, for the gateway to resolve.
      def prepare_dispute(path, id, reason, idempotency_key: nil)
        value = reason.to_s.strip
        body = value.empty? ? {} : { reason: value }
        http.post("/payments/#{segment(id)}/#{path}", body,
                  headers: idempotency_headers(idempotency_key), key: :id)
      end

      # Every prepare answers a transaction, with its +id+, but one: the refund's first phase
      # (no +signature+) answers the signing payload, before any transaction exists.
      def prepare_key(operation, body)
        return :id unless operation.to_s == "refund"

        signature = body.is_a?(Hash) ? body[:signature] || body["signature"] : nil
        signature.to_s.empty? ? nil : :id
      end

      # {} when no key, so an un-keyed call sends exactly the headers it sent before.
      def idempotency_headers(key)
        key ? { "Idempotency-Key" => key } : {}
      end
    end
  end
end
