# frozen_string_literal: true

require "socket"

# A real socket: WebMock hands over a whole response, and what is tested here is what
# happens between its headers and its body.
HEAD_OF_A_SUCCESS = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n"

RSpec.describe "A response body that never arrives" do
  let(:hits) { Queue.new }
  let(:server) { TCPServer.new("127.0.0.1", 0) }
  let(:options) { {} }
  let(:client) { Rail0::Client.new(base_url: "http://127.0.0.1:#{server.addr[1]}", timeout: 1, **options) }

  before { WebMock.allow_net_connect! }

  after do
    server.close
    WebMock.disable_net_connect!
  end

  def answer(raw, stall: false)
    held = []
    Thread.new do
      loop do
        socket = server.accept
        length = 0
        while (line = socket.gets) && line != "\r\n"
          length = line.split(":")[1].to_i if line.downcase.start_with?("content-length:")
        end
        socket.read(length)
        hits << true
        socket.write(raw)
        stall ? held << socket : socket.close
      end
    rescue IOError
      nil # the server was closed: the example is over
    end
  end

  def submit = client.payouts.submit("p1", { signed_transaction: "0x1" })

  it "is an error when cut after the headers, on a write and on a list" do
    answer("#{HEAD_OF_A_SUCCESS}Content-Length: 50\r\n\r\n")
    expect { submit }.to raise_error(EOFError, /lost after HTTP 200/)
    expect { client.payments.list }.to raise_error(EOFError, /lost after HTTP 200/)
  end

  it "is an error when cut halfway" do
    answer("#{HEAD_OF_A_SUCCESS}Content-Length: 50\r\n\r\n{\"id\"")
    expect { submit }.to raise_error(EOFError, /lost after HTTP 200/)
  end

  it "is an error when the success is empty, but not on a 204" do
    answer("#{HEAD_OF_A_SUCCESS}Content-Length: 0\r\n\r\n")
    expect { submit }.to raise_error(EOFError, /lost after HTTP 200/)
  end

  it "accepts a 204" do
    answer("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
    expect(client.webhooks.delete("w1")).to be_nil
  end

  it "keeps the status of an error whose body is cut" do
    answer("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 50\r\nConnection: close\r\n\r\n")
    expect { submit }.to raise_error(Rail0::ApiError) { |e| expect(e.status).to eq(502) }
  end

  context "with retries" do
    let(:log) { [] }
    let(:options) { { max_retries: 2, retry_delay: 0, logger: ->(e) { log << e } } }

    it "never repeats a write, and logs it" do
      answer("#{HEAD_OF_A_SUCCESS}Content-Length: 50\r\n\r\n")
      expect { submit }.to raise_error(EOFError)
      expect { client.payments.sign("p1", { signature: "0x1" }) }.to raise_error(EOFError)
      expect(hits.size).to eq(2)
      expect(log.map(&:will_retry)).to eq([false, false])
    end

    it "never repeats a write whose body stalls" do
      answer("#{HEAD_OF_A_SUCCESS}Content-Length: 50\r\n\r\n", stall: true)
      expect { submit }.to raise_error(Net::ReadTimeout)
      expect(hits.size).to eq(1)
    end

    it "never repeats a write that got no answer at all" do
      answer("", stall: true)
      expect { submit }.to raise_error(Net::ReadTimeout)
      expect(hits.size).to eq(1)
    end

    it "repeats a read" do
      answer("#{HEAD_OF_A_SUCCESS}Content-Length: 50\r\n\r\n")
      expect { client.payments.list }.to raise_error(EOFError)
      expect(log.map(&:will_retry)).to eq([true, true, false])
    end
  end
end
