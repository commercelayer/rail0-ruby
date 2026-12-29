# frozen_string_literal: true

require_relative "default_logger"
require_relative "request"

module Rail0
  # @!visibility private
  class HttpClient
    attr_reader :base_url, :timeout, :logger, :max_retries, :retry_delay,
                :retry_on_429, :retry_after_cap

    # @param retry_on_429 [Boolean] retry a rate-limited request, waiting the gateway's
    #   Retry-After (see Rail0::Backoff). OFF by default, deliberately: an automatic
    #   sleep hides back-pressure from the one process that could react to it, and in a
    #   request/response app it turns a 429 into a stalled page. Turn it on for a job.
    #
    #   It does NOT need `max_retries` to be set as well. That pairing is a footgun —
    #   the flag would silently do nothing — so on its own it allows one retry.
    # @param retry_after_cap [Numeric] longest wait to honour, in seconds. The gateway
    #   sends the time left in its throttle window as Retry-After; this bounds any
    #   hostile or misconfigured value from in between.
    def initialize(base_url:, headers: {}, token: nil, timeout: 30, logger: nil,
                   max_retries: 0, retry_delay: 0.2, retry_on_429: false,
                   retry_after_cap: 60)
      @base_url        = base_url.chomp("/")
      @static_headers  = { "Content-Type" => "application/json" }.merge(headers)
      @token           = token
      @timeout         = timeout
      @logger          = checked_logger(logger)
      @max_retries     = max_retries
      @retry_delay     = retry_delay
      @retry_on_429    = retry_on_429
      @retry_after_cap = retry_after_cap
      freeze
    end

    # Headers for one request.
    #
    # A `token` is resolved HERE, per request, rather than baked in at construction:
    # you need a client to call auth.login, and the login's JWT to build the client
    # you actually use, so a header fixed at construction forced a whole new client
    # (and its ten resource objects) on every sign-in and every refresh. Passing a
    # callable — `token: -> { current_jwt }` — keeps one shared client valid across
    # token rotations, which is what a long-lived process needs. A String token is
    # accepted for the simple case, and an explicit Authorization in `headers`
    # still wins so nothing existing changes. (#11)
    #
    # The object stays frozen: what varies is the proc's answer, not this object.
    #
    # `anonymous` drops the Authorization, from either source: the sign-up routes read one
    # as an operator's, so a merchant's session there would change the question asked.
    def headers(anonymous: false)
      return @static_headers.reject { |k, _| k.to_s.casecmp?("Authorization") } if anonymous
      return @static_headers if @token.nil? || @static_headers.key?("Authorization")

      resolved = @token.respond_to?(:call) ? @token.call : @token
      return @static_headers if resolved.nil? || resolved.to_s.empty?

      @static_headers.merge("Authorization" => "Bearer #{resolved}")
    end

    # Shows no token and no header value: an error tracker that captures local variables
    # prints the client (every resource holds this object) as a matter of course.
    def inspect
      "#<#{self.class.name} base_url=#{base_url.inspect}>"
    end

    # @param expect [Symbol] :object (the default) or :array, for a list without paging.
    # @param key [Symbol, nil] a field the gateway always sends on this route. A 2xx that is
    #   not that raises Rail0::UnexpectedResponseError.
    # @param single_attempt [Boolean] never retry (the wait helpers have their own loop).
    def get(path, expect: :object, key: nil, single_attempt: false)
      request(:get, path, expect: expect, key: key, single_attempt: single_attempt)
    end

    # GET a paginated collection endpoint. The gateway returns a bare JSON array
    # with pagination carried in the X-Total-Count / X-Page / X-Per-Page response
    # headers (not a {data, meta} envelope), so this reads the meta back from the
    # headers and wraps the array. Non-paginated array endpoints (blockchains,
    # tokens, payment_methods) use plain #get instead.
    # @return [Hash] { data: Array<Hash>, meta: { page:, per_page:, total:, total_pages:, links:,
    #   next_cursor: } } — next_cursor is set only on a cursor-paged list with a next page.
    def get_list(path)
      request(:get, path, paginated: true)
    end

    # @param headers [Hash] extra headers merged over the client defaults for this
    #   request only (e.g. { "Idempotency-Key" => "..." }).
    # @param key [Symbol, nil] as on {get}.
    # @param anonymous [Boolean] send no Authorization, whatever the client holds.
    def post(path, body = nil, headers: {}, key: nil, anonymous: false)
      request(:post, path, body: body, extra_headers: headers, key: key, anonymous: anonymous)
    end

    def put(path, body = nil, key: nil)
      request(:put, path, body: body, key: key)
    end

    def patch(path, body = nil, key: nil)
      request(:patch, path, body: body, key: key)
    end

    # @param expect [Symbol] :nothing (a 204, the default) or :object.
    def delete(path, expect: :nothing, key: nil)
      request(:delete, path, expect: expect, key: key)
    end

    private

    def request(method, path, **options)
      Request.new(client: self, method: method, path: path, **options).call
    end

    # A plain Logger has no #call. Refused here: found out at the first entry, it would be
    # a log that stays empty without saying why.
    def checked_logger(logger)
      return NULL_LOGGER if logger.nil?
      return logger if logger.respond_to?(:call)

      raise ArgumentError, "logger must respond to #call(entry), got #{logger.class}: pass Rail0::DEFAULT_LOGGER, " \
                           "a Rail0::DefaultLogger, or a callable such as ->(entry) { my_logger.debug(entry.url) }"
    end
  end
end
