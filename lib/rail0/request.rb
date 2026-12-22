# frozen_string_literal: true

require "net/http"
require "json"
require "uri"
require "forwardable"
require_relative "api_error"
require_relative "backoff"
require_relative "default_logger"

module Rail0
  # @!visibility private
  # Executes one logical call against the gateway: builds the URL, retries on
  # network errors per the client's max_retries/retry_delay, translates non-2xx
  # responses into Rail0::ApiError, parses the body (including the paginated
  # {data, meta} envelope), and logs every attempt. One instance per call.
  class Request
    extend Forwardable

    ERRORS = [
      SocketError, Errno::ECONNREFUSED, Errno::ETIMEDOUT,
      Net::OpenTimeout, Net::ReadTimeout, OpenSSL::SSL::SSLError
    ].freeze

    # The connection closed on us. The gateway may have ACTED on the request, so unlike
    # ERRORS these are asked again only for a read.
    DROPPED = [EOFError, Errno::ECONNRESET].freeze

    TYPES = { get: Net::HTTP::Get, post: Net::HTTP::Post,
              put: Net::HTTP::Put, patch: Net::HTTP::Patch,
              delete: Net::HTTP::Delete }.freeze

    def_delegators :client, :base_url, :headers, :timeout, :logger, :max_retries, :retry_delay,
                   :retry_on_429, :retry_after_cap

    attr_reader :client, :method, :path, :body, :paginated, :extra_headers

    def initialize(client:, method:, path:, body:, paginated:, extra_headers:)
      @client        = client
      @method        = method
      @path          = path
      @body          = body
      @paginated     = paginated
      @extra_headers = extra_headers
      freeze
    end

    def call
      url = "#{base_url}#{path}"
      response, duration_ms, attempt = with_retries(url) { |answered| perform(url, answered) }

      unless response.is_a?(Net::HTTPSuccess)
        error_body = parse_error_body(response)
        api_error  = ApiError.new(response.code.to_i, error_code(error_body),
                                  error_message(error_body, response), title: error_body[:title],
                                                                       retry_after: retry_after_seconds(response))
        logger.call(LogEntry.new(
                      method: method.to_s.upcase, url: url, duration_ms: duration_ms, attempt: attempt,
                      request_body: body, status: response.code.to_i, response_body: error_body, error: api_error
                    ))
        raise api_error
      end

      body_data = parse_body(response)
      result    = paginated ? { data: body_data, meta: page_meta(response) } : body_data
      logger.call(LogEntry.new(
                    method: method.to_s.upcase, url: url, duration_ms: duration_ms, attempt: attempt,
                    request_body: body, status: response.code.to_i, response_body: result
                  ))
      result
    end

    private

    # One loop for the two things worth retrying, which fail in different ways: a network
    # error raises, a rate limit comes back as a perfectly good 429 response.
    #
    # A 429 is the one status this SDK retries, and the reason is not that it is common.
    # The gateway rejects it in middleware (Rack::Attack), BEFORE the request reaches the
    # application — so nothing was executed, and retrying carries no risk of doing the
    # work twice. That is not true of a 502 or a timeout on, say, a capture, where the
    # broadcast may already be in flight. Which is why the method does not matter here and
    # a POST is retried like a GET.
    #
    # The sleep is on the CALLING thread. There is no thread pool in this SDK and no
    # promise to wait on: a job that turns retry_on_429 on is choosing to block.
    def with_retries(url)
      attempt = 1
      loop do
        start    = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        answered = {} # filled by the block with the status, once the headers are in
        begin
          response = yield(answered)
        rescue *ERRORS, *DROPPED => e
          will_retry = attempt <= max_retries && resendable?(e, answered)
          logger.call(LogEntry.new(
                        method: method.to_s.upcase, url: url, duration_ms: elapsed_ms(start),
                        attempt: attempt, request_body: body, error: e, will_retry: will_retry
                      ))
          raise unless will_retry

          attempt += 1
          sleep(retry_delay * (2**(attempt - 2)))
          next
        end

        return [response, elapsed_ms(start), attempt] unless retry_throttled?(response, attempt)

        delay = Backoff.throttle_delay(
          retry_after: response["retry-after"], attempt: attempt,
          base: retry_delay, cap: retry_after_cap
        )
        logger.call(LogEntry.new(
                      method: method.to_s.upcase, url: url, duration_ms: elapsed_ms(start), attempt: attempt,
                      request_body: body, status: response.code.to_i,
                      response_body: parse_error_body(response), will_retry: true
                    ))
        attempt += 1
        sleep(delay)
      end
    end

    # A read can always be asked again. A write only when nothing shows that the gateway
    # got it: once it has answered, or closed the connection, it may have done the work.
    def resendable?(error, answered)
      method == :get || (answered.empty? && DROPPED.none? { |type| error.is_a?(type) })
    end

    # Whether this response is a rate limit the client opted into retrying, and whether
    # there is budget left.
    #
    # `max_retries` is what bounds it, except that its default is 0 — so requiring both
    # flags would make retry_on_429 a silent no-op. One retry is the floor when the
    # caller asked for the behaviour at all.
    def retry_throttled?(response, attempt)
      return false unless retry_on_429 && response.code.to_i == 429

      attempt <= [max_retries, 1].max
    end

    # @return [Integer, nil] the Retry-After header as whole seconds, when it is a
    #   positive number. HTTP-date form is not parsed: the gateway never sends one, and
    #   guessing at a date would be worse than admitting we have no instruction.
    def retry_after_seconds(response)
      seconds = Backoff.positive_number(response["retry-after"])
      seconds&.round
    end

    def parse_body(response)
      raw = response.body
      return nil if raw.nil? || raw.strip.empty?

      JSON.parse(raw, symbolize_names: true)
    end

    def page_meta(response)
      links = page_links(response["link"])
      {
        page:        response["x-page"].to_i,
        per_page:    response["x-per-page"].to_i,
        total:       response["x-total-count"].to_i,
        # Zero for an empty collection: "no pages" is what there are, so a pager
        # rendered off this renders none. (rail0-gateway#242)
        total_pages: response["x-total-pages"].to_i,
        links:       links,
        next_cursor: next_cursor(response["x-next-cursor"], links[:next])
      }.freeze
    end

    # The cursor of the next page on a cursor-paged list (the +after:+ of payments.list
    # and payouts.list): the x-next-cursor header, or — should a proxy have dropped it —
    # the +after+ query parameter of the Link +next+. nil on the last page, and on an
    # offset-paged response (whose +next+ carries +page=+, not +after=+).
    def next_cursor(header, next_link)
      cursor = header.to_s.strip
      return cursor unless cursor.empty?
      return nil if next_link.nil?

      query = next_link.split("?", 2)[1]
      return nil if query.nil?

      value = URI.decode_www_form(query).assoc("after")&.last
      value.nil? || value.empty? ? nil : value
    end

    # RFC 8288 Link into { first:, prev:, next:, last: }. `first`/`last` are always
    # sent, `prev`/`next` only where they exist, and the header is ABSENT entirely on
    # an empty collection — so an empty hash here means "no pages", not "unparsed".
    #
    # The URIs are RELATIVE (path + query) and resolve against the URL you requested:
    # the gateway emits them that way so they cannot advertise the wrong scheme
    # through a TLS-terminating proxy.
    def page_links(raw)
      return {}.freeze if raw.nil? || raw.empty?

      raw.scan(/<([^>]+)>\s*;\s*rel="([^"]+)"/)
         .each_with_object({}) { |(uri, rel), acc| acc[rel.to_sym] = uri }
         .freeze
    end

    def connection(uri)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl       = uri.scheme == "https"
      http.open_timeout  = timeout
      http.read_timeout  = timeout
      http.write_timeout = timeout
      # Net::HTTP repeats PUT and DELETE once by itself, unseen by max_retries and the logger.
      http.max_retries = 0 unless method == :get
      # Its default hands over a body shorter than its Content-Length as if it were whole:
      # cut right after the headers it read as nil, so a submitted payout looked like a
      # success with no answer. (Ruby 3.0 lacks the switch; checked_body covers it there.)
      http.ignore_eof = false if http.respond_to?(:ignore_eof=)
      http
    end

    def perform(url, answered)
      uri = URI.parse(url)
      req_class = TYPES.fetch(method, Net::HTTP::Post)
      req = req_class.new(uri.request_uri)
      headers.merge(extra_headers).each { |k, v| req[k] = v }
      req.body = body.to_json if body && %i[post put patch].include?(method)

      response = connection(uri).request(req) do |res|
        answered[:status] = res.code
        # An error keeps its status even when its body is cut.
        res.ignore_eof = true if !res.is_a?(Net::HTTPSuccess) && res.respond_to?(:ignore_eof=)
        res.read_body
      end
      checked_body(response)
    rescue EOFError => e
      raise e if answered.empty?

      raise EOFError, "the response body was lost after HTTP #{answered[:status]}"
    end

    # Only a 204 has nothing to say. Any other success carries JSON, so an empty one lost
    # its body on the way.
    def checked_body(response)
      return response if !response.is_a?(Net::HTTPSuccess) || response.is_a?(Net::HTTPNoContent)
      raise EOFError if response.body.to_s.strip.empty?

      response
    end

    def parse_error_body(response)
      JSON.parse(response.body, symbolize_names: true)
    rescue JSON::ParserError, TypeError
      {}
    end

    # The gateway answers exactly code/title/detail, having DELETED the older aliases
    # rather than dual-sending them (#252) — `status` (the wider family), `message`
    # (equal to detail) and Grape's `error`. The chains that read them could only ever
    # find absent keys, so each collapses to the one field there is. The bare HTTP status
    # stays as the last resort for a body with no text at all.
    def error_code(body)
      body[:code]
    end

    def error_message(body, response = nil)
      body[:detail] || (response && "HTTP #{response.code}")
    end

    def elapsed_ms(start)
      (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000
    end
  end
end
