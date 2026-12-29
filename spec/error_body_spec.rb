# frozen_string_literal: true

RSpec.describe "An error answer's body" do
  let(:client) { Rail0::Client.new(base_url: BASE_URL) }

  def error_for(body, status: 502, headers: {})
    stub_request(:get, "#{BASE_URL}/payments/p1").to_return(status: status, body: body, headers: headers)
    client.payments.get("p1")
  rescue Rail0::ApiError => e
    e
  end

  ['"bad"', "[1]", "null", "3", "<html>", "", '{"code":5,"detail":[1]}'].each do |body|
    it "is still an ApiError with its status when it is #{body.inspect}" do
      expect(error_for(body)).to have_attributes(status: 502, error: "unknown_error", message: "HTTP 502")
    end
  end

  it "is exposed whole, for the extras a code carries" do
    error = error_for('{"code":"payout_in_progress","payout_id":"po-1","token":"0xabc"}', status: 409)
    expect(error.body).to eq({ code: "payout_in_progress", payout_id: "po-1", token: "0xabc" })
    expect(error.hint).to include("payout_id")
    expect(error_for("<html>").body).to be_nil
  end

  it "carries no Retry-After that is not finite or longer than a day" do
    %w[1e999 inf nan 99999999 -1].each do |value|
      expect(error_for("{}", status: 429, headers: { "Retry-After" => value }).retry_after).to be_nil, value
    end
    expect(error_for("{}", status: 429, headers: { "Retry-After" => "3600" }).retry_after).to eq(3600)
    expect(Rail0::Backoff.positive_number("1e999")).to be_nil
  end

  it "has a hint for the codes of a session, a payout and a cursor" do
    %w[payout_in_progress payout_fee_above_prepared fee_changed token_expired token_revoked invalid_token
       missing_authorization account_required foreign_transaction_hash invalid_payment_windows
       default_payment_method invalid_cursor].each do |code|
      expect(Rail0.describe_error(code)).to be_a(String), code
    end
  end
end
