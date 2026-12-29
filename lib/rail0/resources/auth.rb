# frozen_string_literal: true

require_relative "../eth_gem"

module Rail0
  module Resources
    # SIWE (Sign-In With Ethereum) authentication.
    #
    # {nonce} and {verify} are plain HTTP calls with no extra dependencies.
    # {login} runs the full handshake and needs the optional signing gems
    # ('eth' and 'siwe-rb'), which are required lazily so `require "rail0"`
    # works without them.
    #
    # The JWT returned by {verify}/{login} is NOT stored on the client — pass it
    # yourself on subsequent requests via the client's +headers+:
    #   auth = client.auth.login(private_key: "0x...", domain: "api.rail0.xyz")
    #   client = Rail0::Client.new(base_url: BASE, headers: { "Authorization" => "Bearer #{auth[:token]}" })
    class Auth
      # The SIWE statement for signing in — POST /auth. Kept identical to
      # rail0-go's and rail0-ts's, so every SDK puts the same text in front of the
      # user for the same handshake.
      LOGIN_STATEMENT = "Sign in to RAIL0"

      # The SIWE statement for proving ownership of a wallet being registered —
      # POST /accounts/:id/wallets.
      #
      # A SEPARATE statement, and the separation is the security property rather
      # than cosmetic: the gateway binds each endpoint to exactly one of these
      # (Policy::SIWE_LOGIN_STATEMENT / SIWE_WALLET_LINK_STATEMENT) and refuses the
      # other with 422 siwe_purpose_mismatch. A login signature is handed out on
      # every sign-in, so a wallet-link endpoint that also accepted one would let
      # anyone holding a captured login proof bind that address to their OWN
      # account. Never collapse the two into a single constant.
      WALLET_LINK_STATEMENT = "Add this wallet to your RAIL0 account"

      # The SIWE statement for revoking every session of an address —
      # POST /auth/revoke_all. The gateway asserts it exactly
      # (Policy::SIWE_REVOKE_ALL_STATEMENT) for the reason the other two are
      # separate: a proof is spendable at exactly one endpoint, so a captured login
      # signature cannot be replayed to sign its address out everywhere.
      REVOKE_ALL_STATEMENT = "Sign out of RAIL0 everywhere"

      # The SIWE statement for claiming a merchant account — POST /claim. Its own, for the
      # reason the others are separate.
      CLAIM_STATEMENT = "Claim this RAIL0 merchant account with this wallet"

      attr_reader :http

      def initialize(http)
        @http = http
        freeze
      end

      # Fetch a single-use SIWE nonce from the API (POST /auth/nonces).
      # @return [Hash] { nonce:, expires_at: }
      def nonce
        http.post("/auth/nonces", {}, key: :nonce)
      end

      # Submit a pre-built SIWE message and its signature, returning a JWT.
      # @param message   [String] EIP-4361 formatted message string.
      # @param signature [String] 0x-prefixed hex signature.
      # @return [Hash] { token:, address:, account_id:, name:, expires_at:, admin: }
      #
      # +admin+ is true only for an account holding the operator (administrators)
      # grant: the gateway adds the field on an admin's session alone, and it is
      # normalized here to a boolean so a standard login reads false rather than nil.
      # Visibility only — every gated route re-checks the grant per request.
      def verify(message:, signature:)
        session = http.post("/auth", { message: message, signature: signature }, key: :token)
        with_admin_flag(session)
      end

      # Ask for a merchant account (POST /signup). The gateway emails a link; the account is
      # created when the link is claimed ({claim} / {claim_with_key}) by the wallet named here.
      #
      # Sent without an Authorization header, even by a client that has one: the same route
      # with an operator's token is an invite, and any other token is refused.
      #
      # Where the gateway has sign-up switched off the route answers 404.
      # @param name [String] The account's name, unique.
      # @param email [String] Where the link is sent.
      # @param address [String] The merchant's wallet (0x…). The claim must be signed by it.
      # @return [Hash] { status: } — "check_your_email", the same whether or not the email
      #   already has an account.
      def signup(name:, email:, address:)
        http.post("/signup", { name: name, email: email, address: address }, anonymous: true)
      end

      # Complete a sign-up, or an operator's invite, with a SIWE proof you built yourself
      # (POST /claim, no session needed). Creates the account and returns a session, as
      # {verify} does; claiming a completed request again is a login.
      #
      # The message must carry {CLAIM_STATEMENT} and be signed by the wallet the request names.
      # @param token [String] The token in the emailed link (after "#").
      # @param message [String] EIP-4361 message.
      # @param signature [String] 0x-prefixed hex signature.
      # @param terms_version [String] The version of the terms the merchant accepted.
      # @return [Hash] { token:, address:, account_id:, name:, expires_at:, admin: }. Not kept by
      #   the client, as after {login}: build the next one with +token+.
      def claim(token:, message:, signature:, terms_version:)
        session = http.post("/claim", { token: token, message: message, signature: signature,
                                        terms_version: terms_version }, key: :token, anonymous: true)
        with_admin_flag(session)
      end

      # {claim} with the proof made here, as {login} does: nonce, message, signature.
      #
      # Requires the optional 'eth' and 'siwe-rb' gems.
      # @param token [String] The token in the emailed link (after "#").
      # @param private_key [String] 0x-prefixed hex key OF THE WALLET THE REQUEST NAMES.
      # @param domain [String] Host of the API server; same meaning as {login}.
      # @param terms_version [String] The version of the terms the merchant accepted.
      # @param chain_id [Integer] Same meaning and default as {login}.
      # @return [Hash] The session, as {claim}.
      def claim_with_key(token:, private_key:, domain:, terms_version:, chain_id: 1)
        message, signature = sign_proof(private_key, domain, chain_id, CLAIM_STATEMENT)
        claim(token: token, message: message, signature: signature, terms_version: terms_version)
      end

      # End the session whose token this client carries.
      #
      # Per TOKEN, not per address: signing out one process leaves the others signed in.
      # Requires the session it revokes, so the client must be holding one — a client
      # built without a token gets a 401 rather than a silent no-op.
      #
      # `revoked` is the OUTCOME, not a formality, and the reason this returns the body
      # instead of nil. The gateway's denylist fails open by design — a store outage must
      # not sign out the whole platform — so `false` means the token is STILL USABLE until
      # its own expiry, and a caller should treat its copy as compromised rather than
      # assume the session is gone. rail0-go and rail0-ts have had this; Ruby was the one
      # SDK where a long-lived process could not hand a session back. (#19)
      #
      # @return [Hash] { revoked: true|false }
      def logout
        http.post("/auth/logout", {})
      end

      # Revoke a token the caller holds, without it being this client's bearer
      # (POST /auth/revoke): the equivalent of Commerce Layer's POST /oauth/revoke
      # (RFC 7009).
      #
      # The token itself is the proof, so no session is needed and the client's own
      # headers are irrelevant. It is for a token kept elsewhere — a script, a backend,
      # another machine, a log — that {#logout} cannot reach, since logout ends only the
      # bearer. The effect is a logout with that token: it is refused 401 token_revoked
      # from then on, and a write-mode token also ends the session it was minted from.
      #
      # Returns nil for an expired, malformed, foreign or already-revoked token too:
      # there is nothing to revoke, and one answer keeps the route from telling which
      # tokens are live. The error worth handling is Rail0::ApiError 503
      # token_store_unavailable: the denylist could not be written, so the token is
      # STILL USABLE until it expires — retry.
      #
      # @param token [String] the JWT to revoke (a session or a write-mode token).
      # @return [nil]
      def revoke(token:)
        http.post("/auth/revoke", { token: token })
        nil
      end

      # End EVERY session of the address controlled by +private_key+
      # (POST /auth/revoke_all).
      #
      # The answer to a key you no longer trust, and {#logout} cannot be that answer: it
      # is per TOKEN, so an address with five live sessions needs five tokens the caller
      # does not have. This is per ADDRESS and reaches the ones it never saw — including
      # any an attacker is holding.
      #
      # Authorized by a FRESH SIWE PROOF of the address, not by the session: someone
      # reacting to a leaked key holds the wallet, not the stolen token, so requiring the
      # session would make this useless exactly when it is needed. The proof is the same
      # handshake as {#login} — fetch a single-use nonce, build an EIP-4361 message, sign
      # it with EIP-191 personal_sign — but carries {REVOKE_ALL_STATEMENT}, so a login
      # proof cannot be replayed here (the gateway answers 422 siwe_purpose_mismatch).
      # This method used to post an empty body, which the gateway refused on every call,
      # and read `revoked`/`cutoff`, which the gateway never sends.
      #
      # The gateway records a cutoff INSTANT rather than enumerating tokens, so a session
      # minted a moment before the call is refused by its own `iat`. It is self-revoking:
      # the cutoff is just after now, so any token this caller holds dies with the rest —
      # sign in again afterwards. (The client does not store the JWT, so there is nothing
      # local to clear; drop your own copy.)
      #
      # `cutoff_at` is the field worth logging. It says exactly which sessions died, which
      # `revoked_all: true` cannot.
      #
      # Requires the optional 'eth' and 'siwe-rb' gems.
      #
      # @param private_key [String] 0x-prefixed hex private key of the address to sign out.
      # @param domain      [String] Host of the API server (e.g. "api.rail0.xyz").
      # @param chain_id    [Integer] Chain ID to embed; same meaning and default as #login.
      # @return [Hash] { revoked_all: true, cutoff_at: "2026-09-24T18:00:01Z" } — cutoff_at
      #   is an ISO-8601 instant; every token of the address issued before it is refused.
      def revoke_all(private_key:, domain:, chain_id: 1)
        message, signature = sign_proof(private_key, domain, chain_id, REVOKE_ALL_STATEMENT)
        result = http.post("/auth/revoke_all", { message: message, signature: signature })
        { revoked_all: result[:revoked_all], cutoff_at: result[:cutoff_at] }
      end

      # Perform the full SIWE authentication flow:
      #   1. Fetch a nonce
      #   2. Build an EIP-4361 message via siwe-rb
      #   3. Sign it with personal_sign (EIP-191)
      #   4. Verify with the API and return a JWT
      #
      # Requires the optional 'eth' and 'siwe-rb' gems.
      #
      # @param private_key [String] 0x-prefixed hex private key of the account wallet.
      # @param domain      [String] Host of the API server (e.g. "api.rail0.xyz").
      # @param chain_id    [Integer] Chain ID to embed in the SIWE message (default 1).
      #   The gateway accepts 1 or the id of any chain it has active (GET /blockchains);
      #   anything else is refused with 422 siwe_chain_mismatch.
      # @return [Hash] { token:, address:, account_id:, name:, expires_at:, admin: }
      def login(private_key:, domain:, chain_id: 1)
        message, signature = sign_proof(private_key, domain, chain_id, LOGIN_STATEMENT)
        verify(message: message, signature: signature)
      end

      # SIWE proof-of-ownership of the address controlled by +private_key+, to hand
      # to Wallets#create as its +message+ and +signature+.
      #
      # The same handshake as #login — fetch a single-use nonce, build an EIP-4361
      # message, sign it with EIP-191 personal_sign — but it stops short of POST
      # /auth: it does NOT authenticate the client. Registering a wallet proves
      # control of the ADDED address, while the request itself is authorized by the
      # caller's existing session, and the two addresses may differ (a merchant may
      # register several payee wallets under one account).
      #
      # +private_key+ must therefore be the key OF the address being added, not the
      # session key — the gateway rejects a signature that does not recover to the
      # submitted address with 422.
      #
      # Requires the optional 'eth' and 'siwe-rb' gems.
      #
      # @param private_key [String] 0x-prefixed hex private key of the address being added.
      # @param domain      [String] Host of the API server (e.g. "api.rail0.xyz").
      # @param chain_id    [Integer] Chain ID to embed; same meaning and default as #login.
      # @return [Hash] { message:, signature: } — pass straight to Wallets#create.
      def prove_address(private_key:, domain:, chain_id: 1)
        message, signature = sign_proof(private_key, domain, chain_id, WALLET_LINK_STATEMENT)
        { message: message, signature: signature }
      end

      private

      def with_admin_flag(session)
        session.merge(admin: session[:admin] == true)
      end

      # The shared core of every SIWE handshake (login, prove_address, revoke_all, claim).
      # Everything but the STATEMENT is identical, which is precisely why the
      # statement is a parameter and never a default — see the note on the constants.
      def sign_proof(private_key, domain, chain_id, statement)
        ensure_signing_deps!

        nonce_resp = nonce
        key        = build_eth_key(private_key)

        msg = Siwe::Message.new(
          domain:    domain,
          address:   key.address.to_s,
          uri:       "https://#{domain}",
          chain_id:  chain_id,
          nonce:     nonce_resp[:nonce] || nonce_resp["nonce"],
          statement: statement
        )
        message_str = msg.prepare_message
        [message_str, personal_sign(key, message_str)]
      end

      def ensure_signing_deps!
        original_verbose = $VERBOSE
        $VERBOSE = nil
        require "eth"
        # The unrelated `siwe` gem has a siwe.rb too: name the gem, or the require may take that one.
        gem "siwe-rb", "~> 0.2"
        require "siwe"
        # rubocop:disable Lint/Void -- referencing these constants IS the point: it forces the
        # autoloaded parser/message files to load here, while warnings are muted, instead of
        # at the first login where the gem's own warnings would reach the caller's output.
        Siwe::Parser
        Siwe::Message
        # rubocop:enable Lint/Void
      rescue NameError => e
        raise unless e.name == :Parser

        raise LoadError, "client.auth.login needs the 'siwe-rb' gem, but the unrelated 'siwe' gem was loaded first. " \
                         "Remove 'siwe', or do not require it before signing in."
      rescue LoadError => e
        raise e,
              EthGem.load_error_message(
                e, "client.auth.login requires the 'eth' and 'siwe-rb' gems. " \
                   "Add them to your Gemfile: gem 'eth', '~> 0.5'; gem 'siwe-rb', '~> 0.2'"
              )
      ensure
        $VERBOSE = original_verbose
      end

      def build_eth_key(private_key)
        hex = private_key.start_with?("0x") ? private_key[2..] : private_key
        Eth::Key.new(priv: hex)
      end

      def personal_sign(key, message)
        prefixed  = "\x19Ethereum Signed Message:\n#{message.bytesize}#{message}"
        digest    = Eth::Util.keccak256(prefixed)
        sig       = key.sign(digest)
        sig_bytes = [sig].pack("H*")
        "0x#{sig_bytes.unpack1('H*')}"
      end
    end
  end
end
