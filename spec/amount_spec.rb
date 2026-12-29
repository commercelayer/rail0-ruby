# frozen_string_literal: true

require "bigdecimal"
require "spec_helper"
require "rail0/signing"

RSpec.describe "Amounts" do
  let(:client) { Rail0::Client.new(base_url: BASE_URL) }

  before { stub_request(:post, /api\.rail0\.xyz/).to_return(status: 201, body: '{"id":"x"}') }

  it "drops the trailing zeros of the fraction before counting its digits, like the gateway" do
    { "10.50000000" => "10500000", "10.0000000000" => "10000000", "0.000001" => "1",
      "100" => "100000000" }.each do |human, units|
      expect(Rail0::TxVerify.to_base_units(human, 6)).to eq(units), human
    end
    expect { Rail0::TxVerify.to_base_units("10.5000001", 6) }.to raise_error(Rail0::TxVerify::RefusedSignature)
  end

  it "sends a BigDecimal as a plain decimal, and does not touch the caller's Hash" do
    amount = BigDecimal("50.10")
    params = { "amount" => amount, payer: "0x1" }
    client.payments.create(params)
    client.payments.create(amount: amount)
    client.payments.capture_prepare("p", amount)
    client.payments.refund_prepare("p", amount: amount)
    client.payouts.prepare(destination_id: "d", amount: amount)

    expect(a_request(:post, /api/).with { |r| JSON.parse(r.body)["amount"] == "50.1" }).to have_been_made.times(5)
    expect(params["amount"]).to equal(amount)
  end

  it "leaves a Float and a String as they were" do
    client.payments.create(amount: 1.5)
    client.payments.create(amount: "1.50")
    expect(a_request(:post, /api/).with { |r| JSON.parse(r.body)["amount"].is_a?(Float) }).to have_been_made
    expect(a_request(:post, /api/).with { |r| JSON.parse(r.body)["amount"] == "1.50" }).to have_been_made
  end
end
