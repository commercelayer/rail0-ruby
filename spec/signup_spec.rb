# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Sign-up" do
  # Anvil/Hardhat deterministic test key #0 — never use in production.
  let(:key)     { "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80" }
  let(:session) { { token: "jwt-new", address: "0x1", account_id: "a1", name: "Acme", expires_at: "2026-12-31" } }

  # Both ways a client can carry a session.
  {
    "token:" => { token: -> { raise "the token was asked for" } },
    "a String token:" => { token: "jwt" },
    "an Authorization" => { headers: { "authorization" => "Bearer jwt" } }
  }.each do |name, options|
    it "asks for an account, and claims one, with no Authorization from a client with #{name}" do
      client = Rail0::Client.new(base_url: BASE_URL, **options)
      signup = stub_request(:post, "#{BASE_URL}/signup")
               .with(body: { name: "Acme", email: "a@b.test", address: "0x1" }.to_json)
               .to_return(status: 202, body: '{"status":"check_your_email"}')
      claim = stub_request(:post, "#{BASE_URL}/claim")
              .with(body: { token: "t", message: "m", signature: "0x2", terms_version: "v1" }.to_json)
              .to_return(status: 201, body: session.to_json)

      expect(client.auth.signup(name: "Acme", email: "a@b.test", address: "0x1")).to eq({ status: "check_your_email" })
      expect(client.auth.claim(token: "t", message: "m", signature: "0x2", terms_version: "v1"))
        .to eq(session.merge(admin: false))
      expect([signup, claim]).to all(have_been_requested)
      expect(a_request(:post, /api/).with { |r| r.headers.keys.any? { |k| k.casecmp?("authorization") } })
        .not_to have_been_made
    end
  end

  it "claims with a private key: nonce, the claim's own statement, a signature by that wallet" do
    client = Rail0::Client.new(base_url: BASE_URL)
    stub_request(:post, "#{BASE_URL}/auth/nonces").to_return(status: 201, body: '{"nonce":"abcdef1234567890"}')
    sent = nil
    stub_request(:post, "#{BASE_URL}/claim").to_return do |request|
      sent = JSON.parse(request.body)
      { status: 201, body: session.to_json }
    end

    result = client.auth.claim_with_key(token: "t", private_key: key, domain: "api.rail0.xyz", terms_version: "v1")

    expect(result[:token]).to eq("jwt-new")
    expect(sent).to include("token" => "t", "terms_version" => "v1")
    expect(sent["message"]).to include("\nClaim this RAIL0 merchant account with this wallet\n", "abcdef1234567890")
    recovered = Eth::Util.public_key_to_address(Eth::Signature.personal_recover(sent["message"], sent["signature"]))
    expect(recovered.to_s).to eq("0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266")
  end
end
