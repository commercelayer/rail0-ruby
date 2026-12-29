# frozen_string_literal: true

require_relative "query"

module Rail0
  module Resources
    # Account-scoped wallet management (requires JWT).
    #
    # Wallets live under /accounts/{account_id}/wallets, so every method takes the
    # account id as its first argument. +list+ returns the account's wallets, each
    # with its token holdings nested under +tokens+ (a wallet with no matching
    # tokens is still returned with an empty list). +id_or_address+ accepts either
    # the wallet UUID or its 0x address (unique per account).
    #
    # A session is bound to the wallet it signed in with. Reads (list, get, balances)
    # are account-wide, but update, delete and the token-holding methods act only on
    # the session's own wallet: another wallet of the same account raises ApiError 403
    # +not_your_wallet+ (an operator session is exempt). +create+ is suspended for
    # every session (403 +wallet_add_unavailable+).
    class Wallets
      include Query

      attr_reader :http

      def initialize(http)
        @http = http
        freeze
      end

      # List the account's wallets, each with nested token holdings.
      # @param account_id [String] Account UUID.
      # @param chain_id [Integer, nil] Restrict nested tokens to this chain id.
      # @param token_symbol [String, nil] Restrict nested tokens to this symbol (e.g. "USDC").
      # @param active [Boolean, nil] Filter wallets by active flag.
      # @param default [Boolean, nil] Restrict nested holdings to the default one.
      # @param token_active [Boolean, nil] Restrict nested holdings to this active status
      #   (does not hide wallets). Omitted returns holdings whatever their flag.
      # @param sort [String, nil] Comma-separated sort fields; prefix with - for desc.
      # @param page [Integer, nil] Page number (1-based; 1..1,000,000, 400 outside).
      # @param per_page [Integer, nil] Items per page (max 100).
      # @return [Hash] { data: Array<Hash>, meta: { page:, per_page:, total: } }
      def list(account_id, chain_id: nil, token_symbol: nil, active: nil, default: nil,
               token_active: nil, sort: nil, page: nil, per_page: nil)
        query = build_query(chain_id: chain_id, token_symbol: token_symbol, active: active,
                            default: default, token_active: token_active,
                            sort: sort, page: page, per_page: per_page)
        http.get_list("/accounts/#{segment(account_id)}/wallets#{query}")
      end

      # Fetch a single wallet by its id or 0x address.
      # @param account_id [String] Account UUID.
      # @param id_or_address [String] Wallet UUID or 0x address.
      # @return [Hash] id, address, label, active
      def get(account_id, id_or_address)
        http.get(wallet_path(account_id, id_or_address), key: :id)
      end

      # Add a wallet to the account.
      #
      # CURRENTLY UNAVAILABLE: the gateway answers every session ApiError 403
      # +wallet_add_unavailable+ until the merchant wallet-management section lands.
      # The method and its proof shape are kept because that section reuses them.
      #
      # Requires a SIWE PROOF-OF-OWNERSHIP of the address being added, not merely
      # the session JWT: the gateway verifies that +signature+ recovers to
      # +address+ (422 otherwise), consumes the nonce carried in +message+, and
      # enforces global address uniqueness (409 if registered anywhere). The proven
      # address need not be the session address — a merchant may control several
      # payee wallets.
      #
      # Obtain the pair from Auth#prove_address, which signs with the WALLET-LINK
      # statement. A login proof is refused with 422 siwe_purpose_mismatch, so the
      # message cannot simply be one taken from #login.
      #
      #   proof = client.auth.prove_address(private_key: added_key, domain: "api.rail0.xyz")
      #   client.wallets.create(account_id, address: added, **proof, label: "Payouts")
      #
      # @param account_id [String] Account UUID.
      # @param address [String] EVM wallet address (0x, 42 chars) — the address the proof is for.
      # @param message [String] EIP-4361 SIWE message signed by +address+ (from Auth#prove_address).
      # @param signature [String] Signature over +message+ (0x…), proving control of +address+.
      # @param label [String, nil] Human-readable label.
      # @return [Hash] id, address, label, active
      def create(account_id, address:, message:, signature:, label: nil)
        body = { address: address, message: message, signature: signature }
        body[:label] = label unless label.nil?
        http.post("/accounts/#{segment(account_id)}/wallets", body, key: :id)
      end

      # Update a wallet's label and/or active status. Only the wallet the session signed
      # in with: another wallet of the account raises ApiError 403 +not_your_wallet+ (an
      # operator may change any). +active: false+ on the account's only active wallet
      # raises ApiError 422 +last_active_wallet+: login resolves the account from a
      # wallet, so an account with none could neither act nor add one back.
      #
      # +active: true+ is the one write a deactivated wallet's own session may make: it
      # switches the wallet back on when its owner switched it off. A wallet an operator
      # switched off (+deactivated_by+ "operator", or nil on an older switch-off) raises
      # ApiError 403 +wallet_deactivated_by_operator+: only an operator lifts it.
      # @param account_id [String] Account UUID.
      # @param id_or_address [String] Wallet UUID or 0x address.
      # @param label [String, nil] New label.
      # @param active [Boolean, nil] New active status.
      # @return [Hash] id, address, label, active, deactivated_by
      def update(account_id, id_or_address, label: nil, active: nil)
        body = {}
        body[:label]  = label  unless label.nil?
        body[:active] = active unless active.nil?
        http.patch(wallet_path(account_id, id_or_address), body, key: :id)
      end

      # Soft-delete (deactivate) a wallet — the same as +update(active: false)+, so the
      # account's only active wallet raises ApiError 422 +last_active_wallet+, and another
      # wallet than the session's own 403 +not_your_wallet+. Returns HTTP 204.
      # @param account_id [String] Account UUID.
      # @param id_or_address [String] Wallet UUID or 0x address.
      # @return [nil]
      def delete(account_id, id_or_address)
        http.delete(wallet_path(account_id, id_or_address))
      end

      # Read a wallet's live on-chain balances across the configured chains. Each
      # per-chain entry carries the native gas-token balance plus the active ERC-20
      # token balances, or an in-band error when that chain's RPC was unreachable
      # (one dead RPC never hides the other chains' balances).
      # @param account_id [String] Account UUID.
      # @param id_or_address [String] Wallet UUID or 0x address.
      # @param chain_id [Integer, nil] Restrict to one chain id (default: all configured chains).
      # @param token_symbol [String, nil] Restrict tokens to this symbol (default: all active tokens).
      # @return [Hash] wallet_id, address, balances
      def balances(account_id, id_or_address, chain_id: nil, token_symbol: nil)
        query = build_query(chain_id: chain_id, token_symbol: token_symbol)
        http.get("#{wallet_path(account_id, id_or_address)}/balances#{query}")
      end

      # ── Token holdings ────────────────────────────────────────────────────────
      # Which tokens a wallet accepts, on which chains. This is what GET
      # /payment_methods then exposes to buyers, so a merchant onboarding flow that
      # can create a wallet but not configure its tokens cannot finish. (#12)
      #
      # Owner only, and only on the wallet the session signed in with: another wallet
      # of the same account raises ApiError 403 +not_your_wallet+.

      # Accept a token (on a chain) on this wallet.
      #
      # Idempotent by (wallet, chain, token): re-adding an existing holding
      # re-enables it and returns 200 rather than creating a second row (201 is the
      # first-time answer). `default` makes it the wallet's default token, which is
      # the one a buyer is offered first.
      #
      # @param account_id [String] Account UUID.
      # @param id_or_address [String] Wallet UUID or 0x address.
      # @param chain_id [Integer] EVM chain id of the token.
      # @param token [String] Token address (0x, 40 hex).
      # @param default [Boolean, nil] Make this the wallet's default token.
      # @return [Hash] the token holding
      def add_token(account_id, id_or_address, chain_id:, token:, default: nil)
        body = { chain_id: chain_id, token: token }
        body[:default] = default unless default.nil?
        http.post("#{wallet_path(account_id, id_or_address)}/tokens", body)
      end

      # Stop accepting a token on this wallet (soft delete). Returns HTTP 204.
      #
      # `token_id` is the TOKEN's UUID — the `token_id` field on a holding returned
      # by {add_token} / {list}'s nested `tokens` — not an id of the holding row and
      # not the token's contract address. The gateway looks the holding up by
      # (wallet, token_id); the same applies to {enable_token} and {disable_token}.
      #
      # While the wallet accepts other tokens, its active DEFAULT holding cannot be
      # removed: that would leave it with no preferred payment method and nothing saying
      # so, and the gateway answers 422 default_payment_method. Make another token the
      # default first ({add_token} with `default: true` demotes this one in the same
      # transaction), then remove it. The LAST active holding can be removed even as the
      # default: the wallet then accepts nothing, and the gateway clears the flag with it.
      #
      # @return [nil]
      def remove_token(account_id, id_or_address, token_id)
        http.delete("#{wallet_path(account_id, id_or_address)}/tokens/#{segment(token_id)}")
      end

      # Re-enable an existing token holding.
      # @return [Hash] the token holding
      def enable_token(account_id, id_or_address, token_id)
        http.patch("#{wallet_path(account_id, id_or_address)}/tokens/#{segment(token_id)}/enable")
      end

      # Disable an existing token holding without forgetting it — the holding survives,
      # so re-enabling restores it; the first holding enabled on a wallet that accepts
      # nothing becomes its default again.
      #
      # Like {remove_token}, refused with 422 default_payment_method for the wallet's
      # active default holding while other holdings are active — promote another token to
      # default first. The last active holding can be disabled, default flag and all.
      # @return [Hash] the token holding
      def disable_token(account_id, id_or_address, token_id)
        http.patch("#{wallet_path(account_id, id_or_address)}/tokens/#{segment(token_id)}/disable")
      end

      private

      # "/accounts/{account_id}/wallets/{id_or_address}" with both ids escaped by
      # {Query#segment} — the prefix every single-wallet route shares.
      def wallet_path(account_id, id_or_address)
        "/accounts/#{segment(account_id)}/wallets/#{segment(id_or_address)}"
      end
    end
  end
end
