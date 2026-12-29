# frozen_string_literal: true

RSpec.describe "wait_until_settled" do
  let(:options) { {} }
  let(:client) { Rail0::Client.new(base_url: BASE_URL, **options) }
  let(:slept) { [] }

  # Time moves only when the wait sleeps.
  before do
    now = 0.0
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { now }
    allow(Kernel).to receive(:sleep) { |s| now += s.tap { slept << s } }
  end

  def reads(kind, *answers)
    answers = answers.map { |a| a.is_a?(Hash) && !a.key?(:status_code) ? { body: { id: "x", **a }.to_json } : a }
    answers = answers.map { |a| a.is_a?(Hash) && a[:status_code] ? { **a.except(:status_code), status: a[:status_code] } : a }
    answers.reduce(stub_request(:get, "#{BASE_URL}/#{kind}/x")) do |stub, a|
      a.is_a?(Class) ? stub.to_raise(a) : stub.to_return(a)
    end
  end

  it "reads a payment until in_flight is false, whatever its outcome" do
    reads("payments", { in_flight: true }, { in_flight: true }, { in_flight: false, last_error_code: "reverted" })
    expect(client.payments.wait_until_settled("x")).to include(last_error_code: "reverted")
    expect(slept).to eq([3, 3])
  end

  it "answers at once when the payment is already settled, even with no time to wait" do
    reads("payments", { in_flight: false })
    expect(client.payments.wait_until_settled("x", timeout: 0)[:id]).to eq("x")
    expect(slept).to be_empty
  end

  it "does not take a missing in_flight for settled" do
    reads("payments", { status: "signed" })
    expect { client.payments.wait_until_settled("x", timeout: 5) }.to raise_error(Rail0::WaitTimeoutError)
  end

  %w[confirmed failed].each do |status|
    it "reads a payout until it is #{status}" do
      reads("payouts", { status: "pending" }, { status: "submitted" }, { status: status })
      expect(client.payouts.wait_until_settled("x", interval: 1)[:status]).to eq(status)
      expect(slept).to eq([1, 1])
    end
  end

  it "sits out a network error, a 5xx and a 429, honoring its Retry-After" do
    reads("payments", Errno::ECONNRESET, Net::ReadTimeout, { status_code: 503, body: "<html>" },
          { status_code: 429, body: '{"code":"rate_limited"}', headers: { "Retry-After" => "20" } }, { in_flight: false })
    client.payments.wait_until_settled("x")
    expect(slept).to eq([3, 3, 3, 20])
  end

  context "with a client that retries by itself" do
    let(:options) { { max_retries: 5, retry_on_429: true } }

    it "still makes one attempt per read, so nothing sleeps past the deadline" do
      stub = reads("payments", { status_code: 429, body: "{}", headers: { "Retry-After" => "60" } })
      expect { client.payments.wait_until_settled("x", timeout: 10) }.to raise_error(Rail0::WaitTimeoutError)
      expect(slept).to eq([10])
      expect(stub).to have_been_requested.once
    end
  end

  it "raises any other error at once" do
    reads("payments", { status_code: 404, body: '{"code":"not_found"}' })
    expect { client.payments.wait_until_settled("x") }.to raise_error(Rail0::ApiError)
    reads("payouts", { status_code: 200, body: "[]" })
    expect { client.payouts.wait_until_settled("x") }.to raise_error(Rail0::UnexpectedResponseError)
    expect(slept).to be_empty
  end

  it "stops at the deadline with the last record read, never sleeping past it" do
    reads("payouts", { status: "submitted" }, { status_code: 502, body: "" })
    expect { client.payouts.wait_until_settled("x", timeout: 7) }.to raise_error(Rail0::WaitTimeoutError) { |e|
      expect(e).to have_attributes(id: "x", last: include(status: "submitted"))
      expect(e.message).to include("may still complete")
    }
    expect(slept).to eq([3, 3, 1])
  end

  it "refuses an interval that is not positive" do
    [0, -1].each do |interval|
      expect { client.payments.wait_until_settled("x", interval: interval) }.to raise_error(ArgumentError, /interval/)
    end
  end
end
