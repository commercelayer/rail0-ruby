# frozen_string_literal: true

RSpec.describe Rail0::Resources::Events do
  let(:client) { Rail0::Client.new(base_url: BASE_URL) }
  let(:event) do
    { id: "019f8a3d-b781-7b00-8b75-8427f7e591d2", emitted_at: "2026-12-21T10:00:00Z",
      topic: "payouts.confirmed", payout: { id: "po_1" } }
  end

  it "polls GET /events after a cursor, topics comma-separated, next_cursor from x-next-cursor" do
    stub = stub_request(:get, "#{BASE_URL}/events?after=evt_0&topic=payouts.confirmed,payouts.failed&per_page=50")
           .to_return(status: 200, body: [event].to_json,
                      headers: { "Content-Type" => "application/json", "x-next-cursor" => event[:id] })

    page = client.events.list(after: "evt_0", topic: %w[payouts.confirmed payouts.failed], per_page: 50)

    expect(stub).to have_been_requested
    expect(page[:data].first[:topic]).to eq("payouts.confirmed")
    expect(page[:meta][:next_cursor]).to eq(event[:id])
  end

  it "has no next_cursor once caught up" do
    stub_request(:get, "#{BASE_URL}/events")
      .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

    page = client.events.list

    expect(page[:data]).to eq([])
    expect(page[:meta][:next_cursor]).to be_nil
  end
end
