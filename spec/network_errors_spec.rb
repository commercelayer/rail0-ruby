# frozen_string_literal: true

require "socket"
require "fileutils"
require "open3"
require "tmpdir"
require "rbconfig"

RSpec.describe "failures without an HTTP answer" do
  before { WebMock.allow_net_connect! }
  after { WebMock.disable_net_connect! }

  # A real server: the repeat came from Net::HTTP itself, which a stub never runs.
  def with_server(answer)
    server = TCPServer.new("127.0.0.1", 0)
    requests = 0
    held = [] # a socket nobody refers to is closed by the garbage collector
    thread = Thread.new do
      loop do
        socket = server.accept
        requests += 1
        socket.readpartial(4096)
        answer ? socket.write(answer) && socket.close : held << socket
      end
    end
    yield "http://127.0.0.1:#{server.addr[1]}"
    requests
  ensure
    thread&.kill
    server&.close
  end

  it "sends a read that stalls once, not twice" do
    count = with_server(nil) do |url|
      client = Rail0::Client.new(base_url: url, timeout: 0.2)
      expect { client.payments.get("p1") }.to raise_error(Net::ReadTimeout)
    end
    expect(count).to eq(1)
  end

  it "repeats a stalled read max_retries times, no more" do
    count = with_server(nil) do |url|
      client = Rail0::Client.new(base_url: url, timeout: 0.2, max_retries: 1, retry_delay: 0)
      expect { client.payments.get("p1") }.to raise_error(Net::ReadTimeout)
    end
    expect(count).to eq(2)
  end

  it "logs and retries an answer that is not HTTP" do
    entries = []
    count = with_server("garbage\r\n\r\n") do |url|
      client = Rail0::Client.new(base_url: url, max_retries: 1, retry_delay: 0, logger: ->(e) { entries << e })
      expect { client.payments.get("p1") }.to raise_error(Net::HTTPBadResponse)
    end
    expect(count).to eq(2)
    expect(entries.map(&:will_retry)).to eq([true, false])
  end

  [Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::ECONNABORTED, IOError].each do |error|
    it "logs #{error} and retries the read, never the write" do
      entries = []
      client = Rail0::Client.new(base_url: "http://gateway.test", max_retries: 1, retry_delay: 0,
                                 logger: ->(e) { entries << e })
      stub_request(:any, /gateway\.test/).to_raise(error)

      expect { client.payments.get("p1") }.to raise_error(error)
      expect { client.payments.submit("p1", "capture", { signed_transaction: "0x02" }) }.to raise_error(error)
      expect(entries.map { |e| [e.method, e.will_retry] }).to eq([["GET", true], ["GET", false], ["POST", false]])
    end
  end
end

RSpec.describe "loading the signing gems without Bundler" do
  # Ruby 4 ships an openssl that eth refuses, and the first require of it used to win.
  # Gem paths are passed on by hand: Bundler may have installed the gems outside the default ones.
  # BUNDLER_SETUP is how a child process is put back under Bundler.
  def ruby(script, *gem_dirs)
    env = { "RUBYOPT" => nil, "RUBYLIB" => nil, "BUNDLE_GEMFILE" => nil, "BUNDLER_SETUP" => nil,
            "GEM_PATH" => [*gem_dirs, *Gem.path].join(File::PATH_SEPARATOR) }
    Open3.capture2e(env, RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", script)
  end

  it "loads rail0/signing after rail0" do
    out, status = ruby('require "rail0"; require "rail0/signing"; print Rail0::Signing')
    expect([out, status.success?]).to eq(["Rail0::Signing", true])
  end

  # The unrelated `siwe` gem also ships a siwe.rb, without the classes the login uses.
  describe "with the unrelated siwe gem installed" do
    before do
      FileUtils.mkdir_p([File.join(gems, "specifications"), File.join(gems, "gems/siwe-99.0.0/lib")])
      File.write(File.join(gems, "gems/siwe-99.0.0/lib/siwe.rb"), "module Siwe; class Message; end; end")
      spec = Gem::Specification.new("siwe", "99.0.0") { |s| s.files = ["lib/siwe.rb"] }
      File.write(File.join(gems, "specifications/siwe-99.0.0.gemspec"), spec.to_ruby)
    end

    after { FileUtils.remove_entry(gems) }

    let(:gems) { Dir.mktmpdir }
    let(:load_deps) { "Rail0::Resources::Auth.allocate.send(:ensure_signing_deps!)" }

    it "loads siwe-rb" do
      out, status = ruby("require 'rail0'; #{load_deps}; print Siwe::Parser", gems)
      expect([out, status.success?]).to eq(["Siwe::Parser", true])
    end

    it "names the gem to remove when the other one was loaded first" do
      out, = ruby("gem 'siwe', '99.0.0'; require 'siwe'; require 'rail0'; " \
                  "begin; #{load_deps}; rescue LoadError => e; print e.message; end", gems)
      expect(out).to include("unrelated 'siwe' gem was loaded first")
    end
  end
end

RSpec.describe "signing in without the signing gems" do
  it "names the gems to add" do
    auth = Rail0::Resources::Auth.allocate # not frozen, so that its #require can be stubbed
    allow(auth).to receive(:require).with("eth").and_raise(LoadError, "cannot load such file -- eth")
    expect { auth.send(:ensure_signing_deps!) }.to raise_error(LoadError, /requires the 'eth' and 'siwe-rb' gems/)
  end
end

RSpec.describe Rail0::EthGem do
  it "says to add the gem only when it is missing" do
    expect(described_class.load_error_message(LoadError.new("cannot load such file -- eth"), "add it")).to eq("add it")
  end

  it "names the conflict when another version was loaded first" do
    conflict = Gem::ConflictError.allocate
    allow(conflict).to receive(:message).and_return("Unable to activate eth")
    expect(described_class.load_error_message(conflict, "add it")).to match(/\AUnable to activate eth\. .*Bundler/)
  end
end

RSpec.describe "analytics filters" do
  let(:analytics) { Rail0::Client.new(base_url: "http://gateway.test").analytics }

  it "refuses an unknown filter instead of answering for the whole account" do
    expect { analytics.summary(chain: 5042, mode: "charge") }
      .to raise_error(ArgumentError, /unknown filter: chain \(accepted: mode, .*chain_id/)
    expect { analytics.timeseries(since: "x", until: "y") }.to raise_error(ArgumentError, /filters: since, until/)
    expect { analytics.breakdown(by: "token", interval: "day") }.to raise_error(ArgumentError, /interval/)
  end
end
