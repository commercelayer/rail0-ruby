# frozen_string_literal: true

require "stringio"

RSpec.describe "The logger" do
  let(:body) { { id: "p1", token: "0xtok", nested: [{ shared_secret: "s3cret", Signature: "0xsig" }] } }

  before { stub_request(:any, /api\.rail0\.xyz/).to_return(status: 202, body: body.to_json) }

  it "never changes the outcome of a request by raising" do
    client = Rail0::Client.new(base_url: BASE_URL, logger: ->(_) { raise "disk full" })
    expect(client.payouts.submit("p1", { signed_transaction: "0x1" })[:id]).to eq("p1")
    stub_request(:any, /api\.rail0\.xyz/).to_return(status: 422, body: '{"code":"nope"}')
    expect { client.payouts.submit("p1", {}) }.to raise_error(Rail0::ApiError)
    stub_request(:any, /api\.rail0\.xyz/).to_timeout
    expect { client.payouts.submit("p1", {}) }.to raise_error(Net::OpenTimeout)
  end

  it "is refused by the constructor when it cannot be called" do
    expect { Rail0::Client.new(base_url: BASE_URL, logger: Logger.new(StringIO.new)) }
      .to raise_error(ArgumentError, /#call.*Rail0::DefaultLogger/)
  end

  it "masks secrets at any depth in the built-in output, and leaves the real body alone" do
    out     = StringIO.new
    client  = Rail0::Client.new(base_url: BASE_URL, logger: Rail0::DefaultLogger.new(out))
    request = { message: "siwe-text", signature: "0xsig", "private_key" => "0xkey", signed_transaction: "0xraw",
                Authorization: "Bearer jwt", memo: "kept" }
    result = client.payouts.submit("p1", request)

    expect(out.string).to include("[redacted]", "kept", "p1")
    expect(out.string).not_to match(/siwe-text|0xsig|0xkey|0xraw|jwt|0xtok|s3cret/)
    expect(result).to eq(body)
    expect(request[:signature]).to eq("0xsig")
  end

  it "shows a token that is an address, and nothing else that looks like one" do
    out     = StringIO.new
    client  = Rail0::Client.new(base_url: BASE_URL, logger: Rail0::DefaultLogger.new(out))
    address = "0x3600000000000000000000000000000000000000"
    client.payouts.submit("p1", { token: address, nested: [{ "token" => address.sub("36", "AB") }],
                                  private_key: address.sub("36", "11"), signature: address.sub("36", "22") })
    client.payouts.submit("p1", { token: "#{address.sub('36', '33')}00" })
    client.payouts.submit("p1", { token: "#{address.sub('36', '44')}\n" })

    expect(out.string).to include(address, address.sub("36", "AB"))
    expect(out.string).not_to match(/0x(11|22|33|44)0/)
  end

  it "gives a custom logger the raw bodies" do
    entries = []
    Rail0::Client.new(base_url: BASE_URL, logger: ->(e) { entries << e }).payouts.submit("p1", { signature: "0xsig" })
    expect(entries.first.request_body).to eq({ signature: "0xsig" })
    expect(entries.first.response_body).to eq(body)
  end

  it "shows no token and no header value in inspect" do
    client = Rail0::Client.new(base_url: BASE_URL, token: "jwt-secret", headers: { "X-Key" => "key-secret" })
    [client, client.payments, client.payments.http].each { |o| expect(o.inspect).not_to include("secret") }
    request = Rail0::Request.new(client: client.payments.http, method: :post, path: "/x", body: { signature: "sig-secret" })
    expect(request.inspect).not_to include("secret")
  end
end
