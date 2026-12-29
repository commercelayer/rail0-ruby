# frozen_string_literal: true

RSpec.describe "list_all" do
  let(:client) { Rail0::Client.new(base_url: BASE_URL) }

  # Like the gateway: a cursor comes back only when `after` was sent, blank for the first page.
  def page(path, query, ids, next_cursor: nil)
    stub_request(:get, "#{BASE_URL}#{path}").with(query: query)
                                            .to_return(body: ids.map { |id| { id: id } }.to_json,
                                                       headers: next_cursor ? { "X-Next-Cursor" => next_cursor } : {})
  end

  %w[payments payouts].each do |kind|
    it "walks every page of #{kind}, keeping the filters" do
      page("/#{kind}", { status: "failed", per_page: "100", after: "" }, %w[a b], next_cursor: "k1")
      page("/#{kind}", { status: "failed", per_page: "100", after: "k1" }, %w[c])
      expect(client.public_send(kind).list_all(status: "failed").map { |r| r[:id] }).to eq(%w[a b c])
      seen = []
      client.public_send(kind).list_all(status: "failed") { |r| seen << r[:id] }
      expect(seen).to eq(%w[a b c])
      # nil would ask for page-number paging, and the walk would end after one page.
      expect(client.public_send(kind).list_all(status: "failed", after: nil).count).to eq(3)
    end

    it "refuses page: on #{kind} before asking anything" do
      expect { client.public_send(kind).list_all(page: 2) }.to raise_error(ArgumentError, /page:/)
    end
  end

  it "fetches a page only when it is reached" do
    first = page("/payments", { per_page: "2", after: "" }, %w[a b], next_cursor: "k1")
    expect(client.payments.list_all(per_page: 2).first(2).size).to eq(2)
    expect(client.payments.list_all(per_page: 2).lazy.map { |r| r[:id] }.first).to eq("a")
    expect(first).to have_been_requested.twice
  end

  it "stops with an error when the gateway repeats the cursor" do
    page("/payouts", { per_page: "100", after: "" }, %w[a], next_cursor: "k1")
    page("/payouts", { per_page: "100", after: "k1" }, %w[b], next_cursor: "k1")
    seen = []
    expect { client.payouts.list_all { |r| seen << r[:id] } }
      .to raise_error(Rail0::UnexpectedResponseError, /cursor/)
    expect(seen).to eq(%w[a])
  end

  it "walks events from the given one until caught up" do
    page("/events", { per_page: "100", after: "e1", topic: "payments.captured" }, %w[e2], next_cursor: "e2")
    page("/events", { per_page: "100", after: "e2", topic: "payments.captured" }, %w[e3])
    expect(client.events.list_all(after: "e1", topic: "payments.captured").map { |e| e[:id] }).to eq(%w[e2 e3])
    page("/events", { per_page: "100" }, [])
    expect(client.events.list_all.to_a).to eq([])
  end
end
