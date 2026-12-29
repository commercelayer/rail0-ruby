# frozen_string_literal: true

# A 2xx is not proof that the gateway did what was asked: something in between can answer in
# its place. Handing that back as a payment, or as an empty list, hides it.
RSpec.describe "A success that is not what the call expects" do
  let(:entries) { [] }
  let(:client) { Rail0::Client.new(base_url: BASE_URL, token: "jwt", max_retries: 2, logger: ->(e) { entries << e }) }

  def answer(body, status: 200)
    stub_request(:any, /api\.rail0\.xyz/).to_return(status: status, body: body)
  end

  def unexpected(reason) = raise_error(Rail0::UnexpectedResponseError, /#{reason}/)

  it "raises on a body that is not JSON, says a write may have happened, and is not retried" do
    answer("<html>s3cret</html>", status: 202)
    expect { client.payouts.submit("p1", { signed_transaction: "0x1" }) }.to raise_error(
      Rail0::UnexpectedResponseError
    ) { |e|
      expect(e).to have_attributes(status: 202, http_method: "POST", path: "/payouts/p1/submit")
      expect(e.message).to include("may have been carried out")
      expect(e.message).not_to include("s3cret")
      expect(e.cause).to be_nil
    }
    expect(a_request(:any, /api/)).to have_been_made.once
    expect(entries.map(&:error)).to match([an_instance_of(Rail0::UnexpectedResponseError)])
    expect(entries.first.status).to eq(202)
  end

  it "raises on a read once, without the warning about writes, and without the query in the path" do
    answer("nonsense")
    expect { client.payments.list(payer: "0xabc") }.to raise_error(Rail0::UnexpectedResponseError) { |e|
      expect(e.path).to eq("/payments")
      expect(e.message).not_to match(/carried out|0xabc/)
    }
    expect(a_request(:any, /api/)).to have_been_made.once
  end

  ['{"data":[]}', "null", '"x"', "3"].each do |body|
    it "raises when a list answers #{body}" do
      answer(body)
      [-> { client.payments.list }, -> { client.events.list }, -> { client.chains.list }, -> { client.tokens.list },
       -> { client.payment_methods.list(address: "0x1") }, -> { client.analytics.timeseries },
       -> { client.analytics.breakdown(by: "chain") }].each { |call| expect(&call).to unexpected("JSON array") }
    end
  end

  ["[]", "null", '"x"', "3", "true"].each do |body|
    it "raises when an object call answers #{body}" do
      answer(body)
      [-> { client.payments.get("p1") }, -> { client.health.get }, -> { client.auth.logout },
       -> { client.analytics.summary }].each { |call| expect(&call).to unexpected("JSON object") }
    end
  end

  # The id is what the next call needs, and every one of these routes always sends it.
  {
    "payments.create"    => ->(c) { c.payments.create(amount: "1") },
    "payments.get"       => ->(c) { c.payments.get("x") },
    "payments.sign"      => ->(c) { c.payments.sign("x", {}) },
    "payments.prepare"   => ->(c) { c.payments.authorize_prepare("x") },
    "refund, phase 2"    => ->(c) { c.payments.refund_prepare("x", amount: "1", signature: "0x1") },
    "payments.capture"   => ->(c) { c.payments.capture("x", {}) },
    "payments.dispute"   => ->(c) { c.payments.dispute("x", {}) },
    "payments.redrive"   => ->(c) { c.payments.redrive("x", "y") },
    "payouts.get"        => ->(c) { c.payouts.get("x") },
    "payouts.prepare"    => ->(c) { c.payouts.prepare(destination_id: "x", amount: "1") },
    "payouts.cancel"     => ->(c) { c.payouts.cancel("x") },
    "destination.get"    => ->(c) { c.payout_destinations.get("x") },
    "destination.delete" => ->(c) { c.payout_destinations.delete("x") },
    "wallets.get"        => ->(c) { c.wallets.get("a", "x") },
    "accounts.get"       => ->(c) { c.accounts.get("x") },
    "webhooks.get"       => ->(c) { c.webhooks.get("x") },
    "webhooks.enable"    => ->(c) { c.webhooks.enable("x") }
  }.each do |name, call|
    it "raises when #{name} answers an object without its id" do
      ['{"status":"ok"}', '{"id":null}', '{"id":""}'].each do |body|
        answer(body)
        expect { call.call(client) }.to unexpected("no `id`")
      end
    end
  end

  it "raises on a session without a token and a nonce without a nonce" do
    answer('{"address":"0x1"}')
    expect { client.auth.verify(message: "m", signature: "0x1") }.to unexpected("no `token`")
    expect { client.auth.nonce }.to unexpected("no `nonce`")
  end

  it "asks no id of the routes that have none, and keeps fields it does not know" do
    answer('{"signing_payload":{},"new_field":"x"}')
    expect(client.payments.refund_prepare("x", amount: "1")).to include(new_field: "x")
    expect(client.health.get).to include(new_field: "x")
    answer('[{"id":"p1","status":"a_new_status","new_field":1}]')
    expect(client.payments.list[:data]).to eq([{ id: "p1", status: "a_new_status", new_field: 1 }])
  end
end
