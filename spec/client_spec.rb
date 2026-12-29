# frozen_string_literal: true

RSpec.describe Rail0::Client do
  let(:client) { Rail0::Client.new(base_url: BASE_URL) }

  def json_headers
    { "Content-Type" => "application/json" }
  end

  def stub_get(path, body, status: 200)
    stub_request(:get, "#{BASE_URL}#{path}")
      .to_return(status: status, body: body.to_json, headers: json_headers)
  end

  # A paginated collection endpoint: bare JSON array body + pagination headers.
  def stub_list(path, items, total: nil, page: 1, per_page: 25)
    total ||= items.size
    stub_request(:get, "#{BASE_URL}#{path}")
      .to_return(status: 200, body: items.to_json, headers: json_headers.merge(
        "X-Total-Count" => total.to_s, "X-Page" => page.to_s, "X-Per-Page" => per_page.to_s
      ))
  end

  def stub_post(path, body, status: 200)
    stub_request(:post, "#{BASE_URL}#{path}")
      .to_return(status: status, body: body.to_json, headers: json_headers)
  end

  def stub_put(path, body, status: 200)
    stub_request(:put, "#{BASE_URL}#{path}")
      .to_return(status: status, body: body.to_json, headers: json_headers)
  end

  def stub_patch(path, body, status: 200)
    stub_request(:patch, "#{BASE_URL}#{path}")
      .to_return(status: status, body: body.to_json, headers: json_headers)
  end

  # ── Health ─────────────────────────────────────────────────────────────────

  describe "health.get" do
    it "returns the gateway health payload" do
      stub_get("/health", HEALTH)
      result = client.health.get
      expect(result[:status]).to eq("ok")
      expect(result[:api_version]).to eq("v1")
      expect(result[:contract_version]).to eq("1.2.1")
    end
  end

  # ── Chains ───────────────────────────────────────────────────────────────

  describe "chains.list" do
    it "returns the blockchain catalog" do
      stub_get("/blockchains", [BLOCKCHAIN])
      result = client.chains.list
      expect(result.first[:chain_id]).to eq(84532)
      expect(result.first[:native_symbol]).to eq("ETH")
    end

    it "passes network_type and symbol filters" do
      stub = stub_get("/blockchains?network_type=testnet&symbol=ETH", [BLOCKCHAIN])
      client.chains.list(network_type: "testnet", symbol: "ETH")
      expect(stub).to have_been_requested
    end
  end

  # ── Tokens ───────────────────────────────────────────────────────────────

  describe "tokens.list" do
    it "returns all tokens when no chain is given" do
      stub_get("/tokens", [TOKEN_INFO])
      result = client.tokens.list
      expect(result.first[:symbol]).to eq("USDC")
    end

    it "filters by chain_id and symbol" do
      stub = stub_get("/tokens?chain_id=84532&symbol=USDC", [TOKEN_INFO])
      client.tokens.list(chain_id: 84532, symbol: "USDC")
      expect(stub).to have_been_requested
    end

    it "treats chain_id 0 as all chains" do
      stub = stub_get("/tokens", [TOKEN_INFO])
      client.tokens.list(chain_id: 0)
      expect(stub).to have_been_requested
    end

    # Omitted, the gateway returns the historical catalogue (retired tokens too), so a
    # checkout picker has to ask for active: true — and false must reach it as well.
    it "forwards the active filter, false included" do
      active   = stub_get("/tokens?active=true", [TOKEN_INFO])
      inactive = stub_get("/tokens?chain_id=84532&active=false", [])
      client.tokens.list(active: true)
      client.tokens.list(chain_id: 84532, active: false)
      expect(active).to have_been_requested
      expect(inactive).to have_been_requested
    end
  end

  # ── Payment methods (public) ─────────────────────────────────────────────

  describe "payment_methods.list" do
    it "lists a merchant's wallets by account_id" do
      stub_get("/payment_methods?account_id=#{ACCOUNT_ID}", [PAYMENT_METHOD_WALLET])
      result = client.payment_methods.list(account_id: ACCOUNT_ID)
      expect(result).to be_an(Array)
      expect(result.first[:address]).to eq(PAYEE)
      expect(result.first).not_to have_key(:id)
      expect(result.first[:tokens].first[:token][:symbol]).to eq("USDC")
    end

    it "lists a single wallet by address" do
      stub = stub_get("/payment_methods?address=#{PAYEE}", [PAYMENT_METHOD_WALLET])
      client.payment_methods.list(address: PAYEE)
      expect(stub).to have_been_requested
    end
  end

  # ── Auth (SIWE) ────────────────────────────────────────────────────────────

  describe "auth.nonce" do
    it "POSTs /auth/nonces and returns the nonce" do
      stub = stub_post("/auth/nonces", NONCE_RESPONSE, status: 201)
      result = client.auth.nonce
      expect(stub).to have_been_requested
      expect(result[:nonce]).to eq("tEsTn0nce42")
    end
  end

  describe "auth.verify" do
    it "POSTs message + signature to /auth and returns a session" do
      stub = stub_request(:post, "#{BASE_URL}/auth")
             .with(body: hash_including("message" => anything, "signature" => anything))
             .to_return(status: 201, body: SESSION_RESPONSE.to_json, headers: json_headers)
      result = client.auth.verify(message: "msg", signature: "0xdeadbeef")
      expect(stub).to have_been_requested
      expect(result[:token]).to eq("signed.jwt.token")
      expect(result[:account_id]).to eq(ACCOUNT_ID)
      expect(result[:name]).to eq("Merchant")
      # A standard session carries no admin field; it reads false, never nil.
      expect(result[:admin]).to be(false)
    end

    it "surfaces the operator grant the gateway puts on an admin session" do
      stub_request(:post, "#{BASE_URL}/auth")
        .to_return(status: 201, body: SESSION_RESPONSE.merge(admin: true).to_json, headers: json_headers)
      result = client.auth.verify(message: "msg", signature: "0xdeadbeef")
      expect(result[:admin]).to be(true)
    end
  end

  # The gateway binds each endpoint to exactly one SIWE statement
  # (Policy::SIWE_LOGIN_STATEMENT / SIWE_WALLET_LINK_STATEMENT) and answers the other
  # with 422 siwe_purpose_mismatch. rail0-go shipped a ProveAddress that reused the
  # login message verbatim, which broke `wallets create` outright and went unnoticed
  # because no SDK test had ever asserted the statement. These pin both directions so
  # the pair cannot converge again.
  #
  # The separation is a security property, not a label: a login signature is handed
  # out on every sign-in, so a wallet-link endpoint that accepted one would let anyone
  # holding a captured login proof bind that address to their own account.
  describe "SIWE statements are purpose-bound" do
    SIWE_TEST_KEY = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"

    it "login signs the login statement and not the wallet-link one" do
      stub_post("/auth/nonces", NONCE_RESPONSE, status: 201)
      sent = nil
      stub_request(:post, "#{BASE_URL}/auth")
        .with do |req|
          sent = JSON.parse(req.body)
          true
        end
        .to_return(status: 201, body: SESSION_RESPONSE.to_json, headers: json_headers)

      client.auth.login(private_key: SIWE_TEST_KEY, domain: "api.rail0.xyz")

      expect(sent["message"]).to include(Rail0::Resources::Auth::LOGIN_STATEMENT)
      expect(sent["message"]).not_to include(Rail0::Resources::Auth::WALLET_LINK_STATEMENT)
    end

    it "prove_address signs the wallet-link statement, and does not authenticate" do
      nonce_stub = stub_post("/auth/nonces", NONCE_RESPONSE, status: 201)
      auth_stub  = stub_request(:post, "#{BASE_URL}/auth")

      proof = client.auth.prove_address(private_key: SIWE_TEST_KEY, domain: "api.rail0.xyz")

      expect(proof[:message]).to include(Rail0::Resources::Auth::WALLET_LINK_STATEMENT)
      expect(proof[:message]).not_to include(Rail0::Resources::Auth::LOGIN_STATEMENT)
      expect(proof[:message]).to include("Nonce: tEsTn0nce42")
      expect(proof[:signature]).to match(/\A0x[0-9a-f]{130}\z/i)

      # Only the nonce endpoint is hit: proving an address must NOT authenticate the
      # client. The wallet write is authorized by the caller's own session, which may
      # be a different address entirely.
      expect(nonce_stub).to have_been_requested
      expect(auth_stub).not_to have_been_requested
    end
  end

  describe "wallets.create" do
    # The proof is not optional: before this the SDK sent {address, label} alone and
    # every registration came back 422 from a gateway that requires it.
    it "POSTs the address together with the SIWE proof" do
      stub = stub_request(:post, "#{BASE_URL}/accounts/#{ACCOUNT_ID}/wallets")
             .with(body: { address: PAYEE, message: "siwe-msg", signature: "0xdeadbeef",
                           label: "Payouts" })
             .to_return(status: 201, body: { id: WALLET_ID, address: PAYEE }.to_json,
                        headers: json_headers)

      client.wallets.create(ACCOUNT_ID, address: PAYEE, message: "siwe-msg",
                                        signature: "0xdeadbeef", label: "Payouts")

      expect(stub).to have_been_requested
    end

    it "requires the proof" do
      expect { client.wallets.create(ACCOUNT_ID, address: PAYEE) }.to raise_error(ArgumentError)
    end
  end

  describe "auth.revoke_all" do
    # The distinction that makes this endpoint worth having: logout ends ONE token, this
    # ends every session of the address — including the ones the caller has never seen,
    # which is the whole case for a leaked key.
    #
    # What a wrong implementation looks like is exactly what this used to be: an empty
    # body (refused by the gateway on every call) and `revoked`/`cutoff` keys the gateway
    # never sends. So this pins the proof's purpose AND the response shape.
    it "POSTs a revoke-all SIWE proof and returns revoked_all and cutoff_at" do
      nonce_stub = stub_post("/auth/nonces", NONCE_RESPONSE, status: 201)
      sent = nil
      revoke_stub = stub_request(:post, "#{BASE_URL}/auth/revoke_all")
                    .with do |req|
                      sent = JSON.parse(req.body)
                      true
                    end
                    .to_return(status: 200, body: { revoked_all: true, cutoff_at: "2026-09-24T18:00:01Z" }.to_json,
                               headers: json_headers)

      result = client.auth.revoke_all(private_key: SIWE_TEST_KEY, domain: "api.rail0.xyz")

      expect(nonce_stub).to have_been_requested
      expect(revoke_stub).to have_been_requested
      expect(sent.keys).to contain_exactly("message", "signature")
      expect(sent["message"]).to include(Rail0::Resources::Auth::REVOKE_ALL_STATEMENT)
      expect(sent["message"]).not_to include(Rail0::Resources::Auth::LOGIN_STATEMENT)
      expect(sent["message"]).to include("Nonce: tEsTn0nce42")
      expect(sent["signature"]).to match(/\A0x[0-9a-f]{130}\z/i)

      # The cutoff, not just the boolean: it says exactly which sessions died.
      expect(result).to eq(revoked_all: true, cutoff_at: "2026-09-24T18:00:01Z")
    end

    it "uses the gateway's exact revoke-all statement" do
      # Must match rail0-gateway Policy::SIWE_REVOKE_ALL_STATEMENT byte for byte; the
      # gateway compares it exactly and answers anything else with 422.
      expect(Rail0::Resources::Auth::REVOKE_ALL_STATEMENT).to eq("Sign out of RAIL0 everywhere")
    end

    it "requires the key and domain for the proof" do
      expect { client.auth.revoke_all }.to raise_error(ArgumentError)
    end
  end

  describe "payments.redrive" do
    # The gateway resolves the transaction id THROUGH the payment, so the path must carry
    # both — a client that built it from the transaction id alone would look correct until
    # it retried a stranger's broadcast.
    it "POSTs the payment-scoped redrive path" do
      stub = stub_post("/payments/#{PAYMENT_ID}/transactions/tx-1/redrive",
                       { id: "tx-1", operation: "capture", status: "pending" })
      result = client.payments.redrive(PAYMENT_ID, "tx-1")
      expect(stub).to have_been_requested
      expect(result[:id]).to eq("tx-1")
    end
  end

  describe "auth.logout" do
    it "POSTs /auth/logout and returns the revocation outcome" do
      stub = stub_post("/auth/logout", { revoked: true })
      result = client.auth.logout
      expect(stub).to have_been_requested
      expect(result[:revoked]).to be(true)
    end

    it "reports revoked: false rather than treating it as success" do
      # The gateway's denylist fails open by design — a store outage must not sign out
      # the whole platform — so false means the token is STILL USABLE until it expires.
      # Swallowing it would tell a caller its session is gone when it is not.
      stub_post("/auth/logout", { revoked: false })
      expect(client.auth.logout[:revoked]).to be(false)
    end
  end

  describe "auth.revoke" do
    it "POSTs the token in the body to /auth/revoke and returns nil" do
      stub = stub_request(:post, "#{BASE_URL}/auth/revoke")
             .with(body: { token: "other.jwt.token" }.to_json)
             .to_return(status: 200, body: "{}", headers: json_headers)
      expect(client.auth.revoke(token: "other.jwt.token")).to be_nil
      expect(stub).to have_been_requested
    end

    it "raises on 503 token_store_unavailable, since the token is still valid" do
      stub_post("/auth/revoke",
                { code: "token_store_unavailable", title: "Service unavailable", detail: "retry" },
                status: 503)
      expect { client.auth.revoke(token: "t") }.to raise_error(Rail0::ApiError) do |err|
        expect(err.status).to eq(503)
        expect(err.error).to eq("token_store_unavailable")
      end
    end
  end

  describe "auth.login" do
    let(:key) { "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80" }

    it "runs the full SIWE flow and produces a 65-byte signature" do
      stub_post("/auth/nonces", NONCE_RESPONSE, status: 201)
      captured = nil
      stub_request(:post, "#{BASE_URL}/auth").to_return do |req|
        captured = JSON.parse(req.body)
        { status: 201, body: SESSION_RESPONSE.to_json, headers: json_headers }
      end

      result = client.auth.login(private_key: key, domain: "api.rail0.xyz")

      expect(result[:token]).to eq("signed.jwt.token")
      expect(captured).to have_key("message")
      expect(captured["signature"]).to match(/\A0x[0-9a-fA-F]{130}\z/)
      expect(captured["message"]).to include("Chain ID: 1") # default login chain
    end

    it "embeds a custom chain_id in the SIWE message when given" do
      stub_post("/auth/nonces", NONCE_RESPONSE, status: 201)
      captured = nil
      stub_request(:post, "#{BASE_URL}/auth").to_return do |req|
        captured = JSON.parse(req.body)
        { status: 201, body: SESSION_RESPONSE.to_json, headers: json_headers }
      end

      client.auth.login(private_key: key, domain: "localhost", chain_id: 5042002)

      expect(captured["message"]).to include("Chain ID: 5042002")
    end

    it "raises Rail0::ApiError when the address is not registered" do
      stub_post("/auth/nonces", NONCE_RESPONSE, status: 201)
      stub_post("/auth", { code: "address_not_registered", title: "Address not registered",
                           detail: "Address is not registered." }, status: 403)

      expect { client.auth.login(private_key: key, domain: "api.rail0.xyz") }
        .to raise_error(Rail0::ApiError) do |err|
          expect(err.status).to eq(403)
          expect(err.error).to eq("address_not_registered")
        end
    end
  end

  # ── Wallets (account-scoped, JWT) ────────────────────────────────────────

  describe "wallets" do
    let(:base) { "/accounts/#{ACCOUNT_ID}/wallets" }

    it "list returns a paginated envelope with meta from headers" do
      stub_list(base, [WALLET_WITH_TOKENS], total: 1, page: 1, per_page: 25)
      result = client.wallets.list(ACCOUNT_ID)
      expect(result[:data].first[:address]).to eq(PAYEE)
      expect(result[:meta]).to eq(page: 1, per_page: 25, total: 1, total_pages: 0, links: {}, next_cursor: nil)
    end

    it "list forwards filters" do
      stub = stub_list("#{base}?chain_id=84532&token_symbol=USDC&active=true", [WALLET_WITH_TOKENS])
      client.wallets.list(ACCOUNT_ID, chain_id: 84532, token_symbol: "USDC", active: true)
      expect(stub).to have_been_requested
    end

    it "list forwards token_active, which narrows the nested holdings" do
      stub = stub_list("#{base}?token_active=false", [WALLET_WITH_TOKENS])
      client.wallets.list(ACCOUNT_ID, token_active: false)
      expect(stub).to have_been_requested
    end

    it "get fetches a single wallet by id or address" do
      stub_get("#{base}/#{WALLET_ID}", WALLET)
      expect(client.wallets.get(ACCOUNT_ID, WALLET_ID)[:id]).to eq(WALLET_ID)
    end

    # This used to assert a body of {address, label} alone, which is what let the
    # missing SIWE proof ship: the gateway requires message + signature and answered
    # every such registration with 422, while the suite stayed green.
    it "create posts address, label and the SIWE proof" do
      stub = stub_request(:post, "#{BASE_URL}#{base}")
             .with(body: { address: PAYEE, message: "siwe-msg", signature: "0xdeadbeef",
                           label: "Merchant wallet" })
             .to_return(status: 201, body: WALLET.to_json, headers: json_headers)
      client.wallets.create(ACCOUNT_ID, address: PAYEE, message: "siwe-msg",
                                        signature: "0xdeadbeef", label: "Merchant wallet")
      expect(stub).to have_been_requested
    end

    it "update sends a real PATCH (not POST)" do
      stub = stub_patch("#{base}/#{WALLET_ID}", WALLET.merge(label: "Renamed"))
      result = client.wallets.update(ACCOUNT_ID, WALLET_ID, label: "Renamed")
      expect(stub).to have_been_requested
      expect(result[:label]).to eq("Renamed")
    end

    it "delete returns nil on 204 (empty body)" do
      stub_request(:delete, "#{BASE_URL}#{base}/#{WALLET_ID}").to_return(status: 204, body: "")
      expect(client.wallets.delete(ACCOUNT_ID, WALLET_ID)).to be_nil
    end

    it "balances returns live on-chain balances" do
      stub_get("#{base}/#{WALLET_ID}/balances", WALLET_BALANCES)
      result = client.wallets.balances(ACCOUNT_ID, WALLET_ID)
      expect(result[:balances].first[:tokens].first[:symbol]).to eq("USDC")
    end

    # Which tokens a wallet accepts is what GET /payment_methods then shows buyers,
    # so these four are what let a merchant finish onboarding through the SDK. (#12)
    describe "token holdings" do
      let(:holding) { { id: TOKEN_HOLDING_ID, active: true, default: false } }

      it "add_token posts chain_id and token, omitting default when not given" do
        stub = stub_request(:post, "#{BASE_URL}#{base}/#{WALLET_ID}/tokens")
               .with(body: { chain_id: 84_532, token: TOKEN }.to_json)
               .to_return(status: 201, body: holding.to_json, headers: json_headers)

        result = client.wallets.add_token(ACCOUNT_ID, WALLET_ID, chain_id: 84_532, token: TOKEN)

        expect(stub).to have_been_requested
        expect(result[:id]).to eq(TOKEN_HOLDING_ID)
      end

      it "add_token forwards default: true" do
        stub = stub_request(:post, "#{BASE_URL}#{base}/#{WALLET_ID}/tokens")
               .with(body: { chain_id: 84_532, token: TOKEN, default: true }.to_json)
               .to_return(status: 200, body: holding.merge(default: true).to_json, headers: json_headers)

        client.wallets.add_token(ACCOUNT_ID, WALLET_ID, chain_id: 84_532, token: TOKEN, default: true)

        expect(stub).to have_been_requested
      end

      # add_token also accepts a wallet ADDRESS in place of the uuid, like every
      # other method on this resource.
      it "add_token accepts a wallet address" do
        stub = stub_request(:post, "#{BASE_URL}#{base}/#{PAYEE}/tokens")
               .to_return(status: 201, body: holding.to_json, headers: json_headers)

        client.wallets.add_token(ACCOUNT_ID, PAYEE, chain_id: 84_532, token: TOKEN)

        expect(stub).to have_been_requested
      end

      it "remove_token returns nil on 204" do
        stub_request(:delete, "#{BASE_URL}#{base}/#{WALLET_ID}/tokens/#{TOKEN_HOLDING_ID}")
          .to_return(status: 204, body: "")

        expect(client.wallets.remove_token(ACCOUNT_ID, WALLET_ID, TOKEN_HOLDING_ID)).to be_nil
      end

      it "enable_token and disable_token PATCH their own sub-paths" do
        enable  = stub_patch("#{base}/#{WALLET_ID}/tokens/#{TOKEN_HOLDING_ID}/enable",  holding.merge(active: true))
        disable = stub_patch("#{base}/#{WALLET_ID}/tokens/#{TOKEN_HOLDING_ID}/disable", holding.merge(active: false))

        expect(client.wallets.enable_token(ACCOUNT_ID, WALLET_ID, TOKEN_HOLDING_ID)[:active]).to be(true)
        expect(client.wallets.disable_token(ACCOUNT_ID, WALLET_ID, TOKEN_HOLDING_ID)[:active]).to be(false)
        expect(enable).to have_been_requested
        expect(disable).to have_been_requested
      end
    end
  end

  # ── Authorization header resolution ────────────────────────────────────────
  #
  # You need a client to call auth.login and the login's JWT to build the client you
  # actually use, so a header fixed at construction forced a new client (and its ten
  # resources) per sign-in and per refresh. (#11)

  describe "token:" do
    def stub_authed_get(token)
      stub_request(:get, "#{BASE_URL}/health")
        .with(headers: { "Authorization" => "Bearer #{token}" })
        .to_return(status: 200, body: HEALTH.to_json, headers: json_headers)
    end

    it "accepts a plain String token" do
      stub = stub_authed_get("static-jwt")
      Rail0::Client.new(base_url: BASE_URL, token: "static-jwt").health.get
      expect(stub).to have_been_requested
    end

    # The point of the seam: ONE client, whose identity follows the proc.
    it "resolves a callable on every request, so a rotated token is picked up" do
      current = "first-jwt"
      client  = Rail0::Client.new(base_url: BASE_URL, token: -> { current })

      first = stub_authed_get("first-jwt")
      client.health.get
      expect(first).to have_been_requested

      current = "second-jwt"
      second = stub_authed_get("second-jwt")
      client.health.get
      expect(second).to have_been_requested
    end

    it "leaves the header off entirely when the callable returns nothing" do
      stub = stub_request(:get, "#{BASE_URL}/health")
             .with { |req| !req.headers.key?("Authorization") }
             .to_return(status: 200, body: HEALTH.to_json, headers: json_headers)

      Rail0::Client.new(base_url: BASE_URL, token: -> {}).health.get

      expect(stub).to have_been_requested
    end

    # An explicit header is the pre-existing way to pass a JWT; it must keep winning
    # so upgrading changes nothing for callers already doing that.
    it "lets an explicit Authorization header win" do
      stub = stub_authed_get("explicit-jwt")

      Rail0::Client.new(
        base_url: BASE_URL,
        headers:  { "Authorization" => "Bearer explicit-jwt" },
        token:    -> { "ignored-jwt" }
      ).health.get

      expect(stub).to have_been_requested
    end
  end

  # ── Payments: core ───────────────────────────────────────────────────────

  describe "payments.create" do
    it "returns an unsigned payment with a signing_payload" do
      stub_post("/payments", PAYMENT_UNSIGNED, status: 201)
      result = client.payments.create(
        chain_id: 84532, mode: "authorize", amount: "100000000",
        token: TOKEN, payer: PAYER, payee: PAYEE
      )
      expect(result[:rail0_id]).to eq(PAYMENT_ID)
      expect(result[:status]).to eq("unsigned")
      expect(result[:signing_payload]).to be_a(Hash)
    end

    it "sends the Idempotency-Key header when given" do
      stub = stub_request(:post, "#{BASE_URL}/payments")
             .with(headers: { "Idempotency-Key" => "key-123" })
             .to_return(status: 201, body: PAYMENT_UNSIGNED.to_json, headers: json_headers)
      client.payments.create({ chain_id: 84532, mode: "charge", amount: "1", token: TOKEN, payer: PAYER, payee: PAYEE },
                             idempotency_key: "key-123")
      expect(stub).to have_been_requested
    end
  end

  describe "payments.get" do
    it "returns current state by rail0_id" do
      stub_get("/payments/#{PAYMENT_ID}", PAYMENT_DETAIL)
      result = client.payments.get(PAYMENT_ID)
      expect(result[:status]).to eq("authorized")
      expect(result[:capturable_amount]).to eq("100000000")
    end
  end

  # Off-chain edits: an explicit nil must reach the wire as JSON null (it clears),
  # while a keyword not passed is not sent at all.
  describe "payments.update" do
    let(:path) { "/payments/#{PAYMENT_ID}" }

    it "PATCHes the description and returns the payment" do
      stub = stub_request(:patch, "#{BASE_URL}#{path}")
             .with(body: { description: "Order #42" }.to_json)
             .to_return(status: 200, body: PAYMENT_DETAIL.merge(description: "Order #42").to_json,
                        headers: json_headers)
      result = client.payments.update(PAYMENT_ID, description: "Order #42")
      expect(stub).to have_been_requested
      expect(result[:description]).to eq("Order #42")
      expect(result[:status]).to eq("authorized")
    end

    it "sends JSON null to clear the description" do
      stub = stub_request(:patch, "#{BASE_URL}#{path}")
             .with(body: '{"description":null}')
             .to_return(status: 200, body: PAYMENT_DETAIL.merge(description: nil).to_json,
                        headers: json_headers)
      expect(client.payments.update(PAYMENT_ID, description: nil)[:description]).to be_nil
      expect(stub).to have_been_requested
    end

    it "requires at least one field" do
      expect { client.payments.update(PAYMENT_ID) }.to raise_error(ArgumentError, /description/)
    end

    # Only the keywords passed reach the wire: a note and a reference leave the
    # description alone, and an explicit nil is sent as null.
    it "sends the payee's note and reference without the description" do
      stub = stub_request(:patch, "#{BASE_URL}#{path}")
             .with(body: { merchant_note: "agreed by email", reference: "ORD-2", reference_origin: nil }.to_json)
             .to_return(status: 200, body: PAYMENT_DETAIL.merge(reference: "ORD-2").to_json,
                        headers: json_headers)
      result = client.payments.update(PAYMENT_ID, merchant_note: "agreed by email", reference: "ORD-2",
                                                  reference_origin: nil)
      expect(stub).to have_been_requested
      expect(result[:reference]).to eq("ORD-2")
    end

    it "surfaces a 422 over-length description as an ApiError" do
      stub_patch(path, { code: "validation_failed", detail: "description is too long" }, status: 422)
      expect { client.payments.update(PAYMENT_ID, description: "x" * 256) }
        .to raise_error(Rail0::ApiError) do |err|
          expect(err.status).to eq(422)
          expect(err.error).to eq("validation_failed")
        end
    end

    it "surfaces a non-participant's 404 as an ApiError" do
      stub_patch(path, { code: "not_found", detail: "payment not found" }, status: 404)
      expect { client.payments.update(PAYMENT_ID, description: "x") }
        .to raise_error(Rail0::ApiError) { |e| expect(e.status).to eq(404) }
    end
  end

  describe "webhooks.test" do
    it "POSTs to the test route and returns the delivery result" do
      stub = stub_request(:post, "#{BASE_URL}/webhooks/wh-1/test")
             .to_return(status: 200, headers: json_headers,
                        body: { delivered: false, response_code: "401", response_message: "bad signature",
                                error_reason: nil, duration_ms: 12 }.to_json)
      result = client.webhooks.test("wh-1")
      expect(stub).to have_been_requested
      expect(result).to include(delivered: false, response_code: "401")
    end
  end

  describe "payments.list" do
    it "returns a paginated envelope and forwards filters" do
      stub = stub_list("/payments?status=authorized&disputed=false&chain_id=84532",
                       [PAYMENT_DETAIL], total: 1)
      result = client.payments.list(status: "authorized", disputed: false, chain_id: 84532)
      expect(stub).to have_been_requested
      expect(result[:meta][:total]).to eq(1)
    end

    it "forwards the operation filter (payments carrying such a transaction)" do
      stub = stub_list("/payments?operation=dispute", [PAYMENT_DETAIL])
      client.payments.list(operation: "dispute")
      expect(stub).to have_been_requested
    end

    # The operator's cross-account list rides on the same call behind scope: "all"; the
    # three filters that exist only there go out by their gateway names, has_error as a
    # tri-state (false is a filter, not an absence) and expiring_within in seconds.
    it "forwards scope=all with the operator-only filters, false included" do
      stub = stub_list("/payments?scope=all&account_id=019f8a3d-b781-7b00-8b75-8427f7e591d2" \
                       "&has_error=false&expiring_within=86400", [PAYMENT_DETAIL])
      client.payments.list(scope: "all", account_id: "019f8a3d-b781-7b00-8b75-8427f7e591d2",
                           has_error: false, expiring_within: 86_400)
      expect(stub).to have_been_requested
    end
  end

  describe "payments.transactions" do
    it "lists transactions with filters" do
      stub_list("/payments/#{PAYMENT_ID}/transactions?operation=capture", [SUBMIT_RESPONSE])
      result = client.payments.transactions(PAYMENT_ID, operation: "capture")
      expect(result[:data].first[:operation]).to eq("authorize")
    end

    # The filter accepts every value a transaction row can carry, not only the six
    # prepare/submit operations — a dispute poll is the case that once 400'd.
    it "documents the transaction operations as a superset of the prepare/submit ones" do
      ops = Rail0::Resources::Payments::TRANSACTION_OPERATIONS
      expect(ops).to include(*Rail0::Resources::Payments::OPERATIONS, "dispute", "close_dispute")
      expect(ops).to be_frozen
    end
  end

  describe "payments.sign" do
    it "PUTs the payer signature" do
      stub = stub_put("/payments/#{PAYMENT_ID}/sign", PAYMENT_DETAIL.merge(status: "signed"))
      result = client.payments.sign(PAYMENT_ID, { signature: "0x#{'ab' * 65}" })
      expect(stub).to have_been_requested
      expect(result[:status]).to eq("signed")
    end
  end

  describe "payments dispute report-by-hash" do
    # The payer's counterpart to submit_by_hash, which only covers the single-segment
    # /payments/{id}/{operation}/submitted shape — `dispute/close` is two segments, which
    # is why these need their own methods rather than an operation argument.
    it "reports a broadcast dispute by hash" do
      stub = stub_post("/payments/#{PAYMENT_ID}/dispute/submitted", { id: "tx-1", status: "submitted" }, status: 202)
      result = client.payments.dispute_submit_by_hash(PAYMENT_ID, { transaction_hash: "0x#{'ab' * 32}" })
      expect(stub).to have_been_requested
      expect(result[:status]).to eq("submitted")
    end

    it "reports a broadcast close-dispute by hash on the two-segment path" do
      stub = stub_post("/payments/#{PAYMENT_ID}/dispute/close/submitted", { id: "tx-1", status: "submitted" }, status: 202)
      client.payments.close_dispute_submit_by_hash(PAYMENT_ID, { transaction_hash: "0x#{'cd' * 32}" })
      expect(stub).to have_been_requested
    end
  end

  describe "payments.disputes" do
    it "lists a payment's dispute history" do
      stub_list("/payments/#{PAYMENT_ID}/disputes?status=open", [DISPUTE])
      result = client.payments.disputes(PAYMENT_ID, status: "open")
      row = result[:data].first
      expect(row[:status]).to eq("open")
      expect(row[:reason_code]).to eq("not_received")
      expect(row[:reason_description]).to eq("Goods or service not received")
      expect(row[:close_reason_code]).to be_nil
    end
  end

  # ── Disputes (account-level) ───────────────────────────────────────────────

  describe "disputes.list" do
    it "returns a paginated envelope with the embedded payment and forwards status" do
      dispute = DISPUTE.merge(status: "closed", closed_by: "payee",
                              close_reason: Rail0::DisputeReasons::SYSTEM.first.bytes32,
                              close_reason_code: "full_refund",
                              close_reason_description: "Closed automatically by a full refund",
                              payment: PAYMENT_DETAIL.merge(status: "refunded"))
      stub = stub_list("/disputes?status=closed", [dispute])
      result = client.disputes.list(status: "closed")
      expect(stub).to have_been_requested
      row = result[:data].first
      expect(row[:status]).to eq("closed")
      expect(row[:payment][:rail0_id]).to eq(PAYMENT_ID)
      expect(row[:close_reason_code]).to eq("full_refund")
      expect(row[:close_reason_description]).to eq("Closed automatically by a full refund")
    end
  end

  # ── Payments: lifecycle operations ─────────────────────────────────────────

  describe "lifecycle prepare/submit wrappers" do
    it "authorize_prepare returns an unsigned transaction" do
      stub_post("/payments/#{PAYMENT_ID}/authorize/prepare", PREPARE_RESPONSE, status: 201)
      result = client.payments.authorize_prepare(PAYMENT_ID)
      expect(result[:unsigned_transaction]).to eq(UNSIGNED_TX_JSON)
    end

    it "authorize submits the signed tx (202)" do
      stub_post("/payments/#{PAYMENT_ID}/authorize", SUBMIT_RESPONSE, status: 202)
      result = client.payments.authorize(PAYMENT_ID, { signed_transaction: "0x02f8ab" })
      expect(result[:status]).to eq("submitting")
    end

    it "charge_prepare / charge" do
      stub_post("/payments/#{PAYMENT_ID}/charge/prepare", PREPARE_RESPONSE, status: 201)
      stub_post("/payments/#{PAYMENT_ID}/charge", SUBMIT_RESPONSE, status: 202)
      expect(client.payments.charge_prepare(PAYMENT_ID)[:status]).to eq("pending")
      expect(client.payments.charge(PAYMENT_ID, { signed_transaction: "0x02" })[:status]).to eq("submitting")
    end

    it "capture_prepare sends the amount in the body" do
      stub = stub_request(:post, "#{BASE_URL}/payments/#{PAYMENT_ID}/capture/prepare")
             .with(body: { amount: "40000000" })
             .to_return(status: 201, body: PREPARE_RESPONSE.to_json, headers: json_headers)
      client.payments.capture_prepare(PAYMENT_ID, "40000000")
      expect(stub).to have_been_requested
    end

    it "void_prepare / void" do
      stub_post("/payments/#{PAYMENT_ID}/void/prepare", PREPARE_RESPONSE, status: 201)
      stub_post("/payments/#{PAYMENT_ID}/void", SUBMIT_RESPONSE, status: 202)
      expect(client.payments.void_prepare(PAYMENT_ID)[:operation]).to eq("authorize")
      expect(client.payments.void(PAYMENT_ID, { signed_transaction: "0x02" })[:status]).to eq("submitting")
    end

    it "release_prepare defaults to an empty body and accepts from" do
      empty = stub_request(:post, "#{BASE_URL}/payments/#{PAYMENT_ID}/release/prepare")
              .with(body: {}).to_return(status: 201, body: PREPARE_RESPONSE.to_json, headers: json_headers)
      client.payments.release_prepare(PAYMENT_ID)
      expect(empty).to have_been_requested

      with_from = stub_request(:post, "#{BASE_URL}/payments/#{PAYMENT_ID}/release/prepare")
                  .with(body: { from: PAYER }).to_return(status: 201, body: PREPARE_RESPONSE.to_json, headers: json_headers)
      client.payments.release_prepare(PAYMENT_ID, from: PAYER)
      expect(with_from).to have_been_requested
    end

    it "refund_prepare phase-1 (amount only) returns a signing payload" do
      stub = stub_request(:post, "#{BASE_URL}/payments/#{PAYMENT_ID}/refund/prepare")
             .with(body: { amount: "50000000" })
             .to_return(status: 200, body: REFUND_SIGNING_RESPONSE.to_json, headers: json_headers)
      result = client.payments.refund_prepare(PAYMENT_ID, amount: "50000000")
      expect(stub).to have_been_requested
      expect(result[:signing_payload][:primaryType]).to eq("ReceiveWithAuthorization")
    end

    it "refund_prepare phase-2 (amount + signature) returns an unsigned tx" do
      stub = stub_request(:post, "#{BASE_URL}/payments/#{PAYMENT_ID}/refund/prepare")
             .with(body: { amount: "50000000", signature: "0x#{'cd' * 65}" })
             .to_return(status: 201, body: PREPARE_RESPONSE.to_json, headers: json_headers)
      client.payments.refund_prepare(PAYMENT_ID, amount: "50000000", signature: "0x#{'cd' * 65}")
      expect(stub).to have_been_requested
    end

    it "refund_prepare phase-2 sends the optional reason and note" do
      stub = stub_request(:post, "#{BASE_URL}/payments/#{PAYMENT_ID}/refund/prepare")
             .with(body: { amount: "50000000", signature: "0x#{'cd' * 65}", reason: "returned", note: "Item came back" })
             .to_return(status: 201, body: PREPARE_RESPONSE.to_json, headers: json_headers)
      client.payments.refund_prepare(PAYMENT_ID, amount: "50000000", signature: "0x#{'cd' * 65}",
                                                 reason: :returned, note: "Item came back")
      expect(stub).to have_been_requested
    end

    it "refund submits the signed tx" do
      stub_post("/payments/#{PAYMENT_ID}/refund", SUBMIT_RESPONSE, status: 202)
      expect(client.payments.refund(PAYMENT_ID, { signed_transaction: "0x02" })[:status]).to eq("submitting")
    end
  end

  describe "generic prepare/submit/submit_by_hash" do
    it "prepare posts to /{op}/prepare" do
      stub_post("/payments/#{PAYMENT_ID}/capture/prepare", PREPARE_RESPONSE, status: 201)
      expect(client.payments.prepare(PAYMENT_ID, "capture", { amount: "1" })[:status]).to eq("pending")
    end

    it "submit posts to /{op}" do
      stub_post("/payments/#{PAYMENT_ID}/capture", SUBMIT_RESPONSE, status: 202)
      expect(client.payments.submit(PAYMENT_ID, "capture", { signed_transaction: "0x02" })[:status]).to eq("submitting")
    end

    it "submit_by_hash posts the hash to /{op}/submitted" do
      stub = stub_request(:post, "#{BASE_URL}/payments/#{PAYMENT_ID}/capture/submitted")
             .with(body: { transaction_hash: "0x#{'ee' * 32}" })
             .to_return(status: 202, body: SUBMIT_RESPONSE.to_json, headers: json_headers)
      client.payments.submit_by_hash(PAYMENT_ID, "capture", { transaction_hash: "0x#{'ee' * 32}" })
      expect(stub).to have_been_requested
    end
  end

  # ── Payments: disputes (payer-driven) ──────────────────────────────────────

  describe "dispute operations" do
    # The gateway made `reason` optional again (rail0-gateway#382): omitted, nil or blank,
    # the SDK leaves it out of the body and the dispute records no reason (zero bytes32).
    it "dispute_prepare and close_dispute_prepare omit a missing or blank reason" do
      open_stub = stub_request(:post, "#{BASE_URL}/payments/#{PAYMENT_ID}/dispute/prepare")
                  .with(body: {}).to_return(status: 201, body: PREPARE_RESPONSE.to_json, headers: json_headers)
      close_stub = stub_request(:post, "#{BASE_URL}/payments/#{PAYMENT_ID}/dispute/close/prepare")
                   .with(body: {}).to_return(status: 201, body: PREPARE_RESPONSE.to_json, headers: json_headers)
      client.payments.dispute_prepare(PAYMENT_ID)
      client.payments.dispute_prepare(PAYMENT_ID, reason: nil)
      client.payments.close_dispute_prepare(PAYMENT_ID, reason: "  ")
      expect(open_stub).to have_been_requested.twice
      expect(close_stub).to have_been_requested.once
    end

    it "reads back a dispute with no reason" do
      zero = "0x#{'0' * 64}"
      stub_list("/payments/#{PAYMENT_ID}/disputes",
                [DISPUTE.merge(reason: zero, reason_code: nil, reason_description: "No reason given")])
      row = client.payments.disputes(PAYMENT_ID)[:data].first
      expect(row[:reason]).to eq(zero)
      expect(row[:reason_code]).to be_nil
      expect(row[:reason_description]).to eq("No reason given")
    end

    it "dispute_prepare sends a code, a symbol code or a bytes32 as given" do
      bytes32 = Rail0::DisputeReasons.find(:open, "not_as_described").bytes32
      ["not_received", :duplicate, bytes32].each do |reason|
        stub = stub_request(:post, "#{BASE_URL}/payments/#{PAYMENT_ID}/dispute/prepare")
               .with(body: { reason: reason.to_s }).to_return(status: 201, body: PREPARE_RESPONSE.to_json, headers: json_headers)
        client.payments.dispute_prepare(PAYMENT_ID, reason: reason)
        expect(stub).to have_been_requested
      end
    end

    it "close_dispute_prepare sends its reason" do
      stub = stub_request(:post, "#{BASE_URL}/payments/#{PAYMENT_ID}/dispute/close/prepare")
             .with(body: { reason: "withdrawn" }).to_return(status: 201, body: PREPARE_RESPONSE.to_json, headers: json_headers)
      client.payments.close_dispute_prepare(PAYMENT_ID, reason: :withdrawn)
      expect(stub).to have_been_requested
    end

    it "surfaces unknown_dispute_reason with its hint" do
      stub_request(:post, "#{BASE_URL}/payments/#{PAYMENT_ID}/dispute/close/prepare")
        .to_return(status: 422, headers: json_headers,
                   body: { code: "unknown_dispute_reason", title: "Unknown dispute reason",
                           detail: "The reason is not one of the dispute reasons this operation accepts." }.to_json)
      error = begin
        client.payments.close_dispute_prepare(PAYMENT_ID, reason: "full_refund")
      rescue Rail0::ApiError => e
        e
      end
      expect(error.status).to eq(422)
      expect(error.error).to eq("unknown_dispute_reason")
      expect(Rail0.describe_error(error.error)).to include("full_refund is system-only")
    end

    it "dispute submits the signed tx" do
      stub_post("/payments/#{PAYMENT_ID}/dispute", SUBMIT_RESPONSE, status: 202)
      expect(client.payments.dispute(PAYMENT_ID, { signed_transaction: "0x02" })[:status]).to eq("submitting")
    end

    it "close_dispute_prepare / close_dispute hit the /dispute/close paths" do
      stub_post("/payments/#{PAYMENT_ID}/dispute/close/prepare", PREPARE_RESPONSE)
      stub_post("/payments/#{PAYMENT_ID}/dispute/close", SUBMIT_RESPONSE, status: 202)
      expect(client.payments.close_dispute_prepare(PAYMENT_ID, reason: "withdrawn")[:operation]).to eq("authorize")
      expect(client.payments.close_dispute(PAYMENT_ID, { signed_transaction: "0x02" })[:status]).to eq("submitting")
    end
  end

  # ── Webhooks (JWT) ─────────────────────────────────────────────────────────

  describe "webhooks" do
    it "list returns a paginated envelope" do
      stub_list("/webhooks?topic=payments.captured", [WEBHOOK])
      result = client.webhooks.list(topic: "payments.captured")
      expect(result[:data].first[:topics]).to include("payments.captured")
    end

    it "create returns the one-time shared_secret" do
      stub = stub_request(:post, "#{BASE_URL}/webhooks")
             .with(body: { name: "orders", callback_url: "https://merchant.example/hook",
                           topics: ["payments.captured", "payments.refunded"] })
             .to_return(status: 201, body: WEBHOOK_WITH_SECRET.to_json, headers: json_headers)
      result = client.webhooks.create(name: "orders", callback_url: "https://merchant.example/hook",
                                      topics: ["payments.captured", "payments.refunded"])
      expect(stub).to have_been_requested
      expect(result[:shared_secret]).to eq("whsec_test_abc123")
    end

    it "get / update / delete" do
      stub_get("/webhooks/#{WEBHOOK_ID}", WEBHOOK)
      expect(client.webhooks.get(WEBHOOK_ID)[:id]).to eq(WEBHOOK_ID)

      stub_patch("/webhooks/#{WEBHOOK_ID}", WEBHOOK.merge(name: "renamed"))
      expect(client.webhooks.update(WEBHOOK_ID, name: "renamed")[:name]).to eq("renamed")

      stub_request(:delete, "#{BASE_URL}/webhooks/#{WEBHOOK_ID}").to_return(status: 204, body: "")
      expect(client.webhooks.delete(WEBHOOK_ID)).to be_nil
    end

    it "enable / disable / reset_circuit are no-body PUTs returning the webhook" do
      %w[enable disable reset_circuit].each do |action|
        stub_put("/webhooks/#{WEBHOOK_ID}/#{action}", WEBHOOK)
      end
      expect(client.webhooks.enable(WEBHOOK_ID)[:id]).to eq(WEBHOOK_ID)
      expect(client.webhooks.disable(WEBHOOK_ID)[:id]).to eq(WEBHOOK_ID)
      expect(client.webhooks.reset_circuit(WEBHOOK_ID)[:id]).to eq(WEBHOOK_ID)
    end

    it "rotate_secret returns a fresh shared_secret" do
      stub_put("/webhooks/#{WEBHOOK_ID}/rotate_secret", WEBHOOK_WITH_SECRET)
      expect(client.webhooks.rotate_secret(WEBHOOK_ID)[:shared_secret]).to eq("whsec_test_abc123")
    end

    it "event_callbacks lists deliveries and maps until_time -> until" do
      stub = stub_list("/webhooks/#{WEBHOOK_ID}/event_callbacks?status=failed&until=2026-07-10T00:00:00Z",
                       [{ id: "cb1", status: "failed" }])
      client.webhooks.event_callbacks(WEBHOOK_ID, status: "failed", until_time: "2026-07-10T00:00:00Z")
      expect(stub).to have_been_requested
    end

    it "event_callbacks forwards response_code" do
      stub = stub_list("/webhooks/#{WEBHOOK_ID}/event_callbacks?status=failed&response_code=500",
                       [{ id: "cb1", status: "failed", response_code: "500" }])
      client.webhooks.event_callbacks(WEBHOOK_ID, status: "failed", response_code: 500)
      expect(stub).to have_been_requested
    end

    describe "redeliver" do
      let(:callback_id) { "019f8a3d-c0de-7b00-8b75-8427f7e591d2" }
      let(:path) { "/webhooks/#{WEBHOOK_ID}/event_callbacks/#{callback_id}/redeliver" }

      it "POSTs to the callback's redeliver route and returns the 202 queued answer" do
        stub = stub_post(path, { status: "queued" }, status: 202)
        expect(client.webhooks.redeliver(WEBHOOK_ID, callback_id)).to eq(status: "queued")
        expect(stub).to have_been_requested
      end

      # A callback of another webhook, an unknown id and a payload-less row all 404.
      it "surfaces the gateway's 404 as an ApiError" do
        stub_request(:post, "#{BASE_URL}#{path}")
          .to_return(status: 404, body: { code: "not_found", detail: "event_callback not found" }.to_json,
                     headers: json_headers)
        expect { client.webhooks.redeliver(WEBHOOK_ID, callback_id) }
          .to raise_error(Rail0::ApiError) { |e| expect(e.status).to eq(404) }
      end
    end
  end

  # ── Error handling ─────────────────────────────────────────────────────────

  describe "error handling" do
    it "raises Rail0::ApiError on 422 with code/detail" do
      stub_get("/payments/#{PAYMENT_ID}",
               { code: "payment_not_found", detail: "No payment exists for the given id." }, status: 422)
      expect { client.payments.get(PAYMENT_ID) }
        .to raise_error(Rail0::ApiError) do |err|
          expect(err.status).to eq(422)
          expect(err.error).to eq("payment_not_found")
          expect(err.message).to include("No payment exists")
        end
    end

    it "raises Rail0::ApiError on a 422 state error" do
      stub_post("/payments/#{PAYMENT_ID}/capture",
                { code: "not_capturable", detail: "Payment is not capturable." }, status: 422)
      expect { client.payments.capture(PAYMENT_ID, { signed_transaction: "0x02" }) }
        .to raise_error(Rail0::ApiError) { |err| expect(err.error).to eq("not_capturable") }
    end
  end

  # ── Logging ──────────────────────────────────────────────────────────────

  describe "logging" do
    it "calls the logger with a success LogEntry" do
      entries = []
      logged = Rail0::Client.new(base_url: BASE_URL, logger: ->(e) { entries << e })
      stub_get("/payments/#{PAYMENT_ID}", PAYMENT_DETAIL)
      logged.payments.get(PAYMENT_ID)
      expect(entries.size).to eq(1)
      expect(entries.first.method).to eq("GET")
      expect(entries.first.status).to eq(200)
    end

    it "DefaultLogger writes to stdout" do
      stub_get("/payments/#{PAYMENT_ID}", PAYMENT_DETAIL)
      expect do
        logged = Rail0::Client.new(base_url: BASE_URL, logger: Rail0::DefaultLogger.new)
        logged.payments.get(PAYMENT_ID)
      end.to output(/\[rail0\]/).to_stdout
    end
  end

  # ── Retry ──────────────────────────────────────────────────────────────────

  describe "retry" do
    it "retries network errors and succeeds" do
      attempt = 0
      stub_request(:get, "#{BASE_URL}/payments/#{PAYMENT_ID}").to_return do
        attempt += 1
        raise SocketError, "connection refused" if attempt < 3

        { status: 200, body: PAYMENT_DETAIL.to_json, headers: json_headers }
      end
      retrying = Rail0::Client.new(base_url: BASE_URL, max_retries: 2, retry_delay: 0)
      expect(retrying.payments.get(PAYMENT_ID)[:rail0_id]).to eq(PAYMENT_ID)
      expect(attempt).to eq(3)
    end

    it "does not retry HTTP errors" do
      attempts = 0
      stub_request(:get, "#{BASE_URL}/payments/#{PAYMENT_ID}").to_return do
        attempts += 1
        { status: 422, body: { code: "payment_not_found", detail: "x" }.to_json, headers: json_headers }
      end
      retrying = Rail0::Client.new(base_url: BASE_URL, max_retries: 2, retry_delay: 0)
      expect { retrying.payments.get(PAYMENT_ID) }.to raise_error(Rail0::ApiError)
      expect(attempts).to eq(1)
    end
  end
end
