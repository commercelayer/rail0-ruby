# frozen_string_literal: true

require "open3"
require "rbconfig"
require "spec_helper"

# Each example is a process of its own, because "once per process" is what is being tested.
RSpec.describe "Signing without amount:" do
  # Anvil/Hardhat deterministic test key #0 — never use in production.
  setup = <<~RUBY
    require "rail0/signing"
    KEY    = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
    SIGNER = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"
    TOKEN  = "0x3600000000000000000000000000000000000000"
    OTHER  = "0x9999999999999999999999999999999999999999"
    PAYMENT = { chain_id: 5042, token: TOKEN, rail0_contract: OTHER, amount: "1000000", decimals: 6 }
    FIELDS  = %w[from:address to:address value:uint256 validAfter:uint256 validBefore:uint256 nonce:bytes32]
              .map { |f| %i[name type].zip(f.split(":")).to_h }
    DOMAIN  = %w[name:string version:string chainId:uint256 verifyingContract:address]
              .map { |f| %i[name type].zip(f.split(":")).to_h }
    PAYLOAD = { primaryType: "ReceiveWithAuthorization",
                types: { EIP712Domain: DOMAIN, ReceiveWithAuthorization: FIELDS },
                domain: { name: "USDC", version: "2", chainId: 5042, verifyingContract: TOKEN },
                message: { from: SIGNER, to: OTHER, value: "1000000", validAfter: "0",
                           validBefore: "2000000000", nonce: "0x" + "ab" * 32 } }
    DATA   = "0xa9059cbb" + OTHER[2..].rjust(64, "0") + "1".rjust(64, "0")
    PAYOUT = { id: "p", chain_id: 5042, token: TOKEN, address: OTHER, amount: "1", purpose: "proof",
               unsigned_transaction: { chain_id: 5042, from: SIGNER, to: TOKEN, value: "0", data: DATA, nonce: 0,
                                       gas_limit: 60_000, max_priority_fee_per_gas: 1, max_fee_per_gas: 2 }.to_json }
    def payload(**o) = Rail0::Signing.sign_signing_payload(PAYLOAD, KEY, payment: PAYMENT, **o)
    def payout(**o)  = Rail0::Signing.sign_payout(PAYOUT.merge(o.delete(:payout) || {}), KEY, **o)
  RUBY

  define_method(:warnings) do |code|
    _, err, status = Open3.capture3(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", setup + code)
    raise err unless status.success?

    err.lines.grep(/without amount:/)
  end

  it "warns once for the payloads and once for the proofs, and still signs" do
    lines = warnings("Warning[:deprecated] = true; 3.times { payload }; 3.times { payout }")
    expect(lines).to match([/sign_signing_payload/, /sign_payout/])
  end

  it "says nothing when amount: is given, or for a payout that is not a proof" do
    expect(warnings('Warning[:deprecated] = true; payload(amount: "1"); payout(amount: "0.000001", decimals: 6); ' \
                    'payout(payout: { purpose: "payout" })')).to be_empty
  end

  it "does not count a warning given while the category was off" do
    expect(warnings("Warning[:deprecated] = false; payload; Warning[:deprecated] = true; payload").size).to eq(1)
  end
end
