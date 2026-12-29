# frozen_string_literal: true

require_relative "http_client"
require_relative "resources/auth"
require_relative "resources/chains"
require_relative "resources/tokens"
require_relative "resources/health"
require_relative "resources/payment_methods"
require_relative "resources/accounts"
require_relative "resources/wallets"
require_relative "resources/payments"
require_relative "resources/disputes"
require_relative "resources/webhooks"
require_relative "resources/events"
require_relative "resources/analytics"
require_relative "resources/payout_destinations"
require_relative "resources/payouts"

module Rail0
  # Entry point for the RAIL0 SDK.
  #
  #   client = Rail0::Client.new(base_url: "https://api.rail0.xyz")
  #   resp   = client.auth.login(private_key: "0x...", domain: "api.rail0.xyz")
  #   resp   = client.payments.create(chain_id: 84532, mode: "authorize", amount: "100.00", token: "0x...", payer: "0x...", payee: "0x...")
  #
  # Most of this API is authenticated: the ENTIRE payments sub-tree (create, sign,
  # every prepare/submit, reads and list) plus wallets, webhooks, disputes and
  # analytics. Only chains, tokens, health and payment_methods are public. The token
  # is supplied via +headers+: pass +{ "Authorization" => "Bearer <jwt>" }+ (obtained
  # from +auth.login+). The SDK does not persist the token for you.
  class Client
    # @!attribute [r] auth
    #   @return [Resources::Auth] SIWE authentication operations.
    # @!attribute [r] chains
    #   @return [Resources::Chains] Public blockchain catalog.
    # @!attribute [r] tokens
    #   @return [Resources::Tokens] Public token catalog.
    # @!attribute [r] health
    #   @return [Resources::Health] Gateway liveness/readiness check.
    # @!attribute [r] payment_methods
    #   @return [Resources::PaymentMethods] Public buyer-facing payment-method discovery.
    # @!attribute [r] accounts
    #   @return [Resources::Accounts] The account's own profile (JWT, holder only).
    # @!attribute [r] wallets
    #   @return [Resources::Wallets] Account-scoped wallet management (JWT).
    # @!attribute [r] payments
    #   @return [Resources::Payments] Payment lifecycle operations.
    # @!attribute [r] disputes
    #   @return [Resources::Disputes] Account-level dispute list (JWT).
    # @!attribute [r] webhooks
    #   @return [Resources::Webhooks] Webhook subscription management (JWT).
    # @!attribute [r] events
    #   @return [Resources::Events] The account's event feed, polled (JWT).
    # @!attribute [r] analytics
    #   @return [Resources::Analytics] Account-scoped payment analytics (JWT).
    # @!attribute [r] payout_destinations
    #   @return [Resources::PayoutDestinations] Where the merchant's payouts go (JWT).
    # @!attribute [r] payouts
    #   @return [Resources::Payouts] Merchant payouts: prepare, sign, submit (JWT).
    attr_reader :auth, :chains, :tokens, :health, :payment_methods,
                :accounts, :wallets, :payments, :disputes, :webhooks, :events, :analytics,
                :payout_destinations, :payouts

    # @param base_url [String] Base URL of the RAIL0 API, e.g. "https://api.rail0.xyz".
    # @param headers [Hash] Default headers merged into every request (e.g. Authorization).
    # @param token [String, #call, nil] Bearer token, or a callable resolved per request
    #   (e.g. +token: -> { current_jwt }+) so one shared client survives a token
    #   refresh. An explicit Authorization in +headers+ takes precedence.
    # @param timeout [Numeric] Timeout in seconds. Default: 30.
    # @param logger [#call, nil] Optional logger, called with a Rail0::LogEntry per attempt.
    #   Pass Rail0::DEFAULT_LOGGER for built-in output, which masks secrets; a callable of your
    #   own gets the raw bodies. A plain Logger has no #call and raises ArgumentError. What a
    #   logger raises never changes the outcome of a request.
    # @param max_retries [Integer] Extra attempts after a network failure. Default: 0.
    # @param retry_delay [Numeric] Base delay in seconds between retries (exponential backoff). Default: 0.2.
    # @param retry_on_429 [Boolean] Retry a rate-limited request, waiting the gateway's
    #   Retry-After. Default: false — an automatic sleep hides back-pressure from the
    #   process that could react to it, and stalls a request/response app. Turn it on in a
    #   job. It works on its own: no need to set +max_retries+ as well.
    # @param retry_after_cap [Numeric] Longest Retry-After to honour, in seconds. Default: 60.
    def initialize(base_url:, headers: {}, token: nil, timeout: 30, logger: nil,
                   max_retries: 0, retry_delay: 0.2, retry_on_429: false, retry_after_cap: 60)
      http = HttpClient.new(
        base_url: base_url, headers: headers, token: token, timeout: timeout,
        logger: logger, max_retries: max_retries, retry_delay: retry_delay,
        retry_on_429: retry_on_429, retry_after_cap: retry_after_cap
      )
      @auth            = Resources::Auth.new(http)
      @chains          = Resources::Chains.new(http)
      @tokens          = Resources::Tokens.new(http)
      @health          = Resources::Health.new(http)
      @payment_methods = Resources::PaymentMethods.new(http)
      @accounts        = Resources::Accounts.new(http)
      @wallets         = Resources::Wallets.new(http)
      @payments        = Resources::Payments.new(http)
      @disputes        = Resources::Disputes.new(http)
      @webhooks        = Resources::Webhooks.new(http)
      @events          = Resources::Events.new(http)
      @analytics       = Resources::Analytics.new(http)
      @payout_destinations = Resources::PayoutDestinations.new(http)
      @payouts             = Resources::Payouts.new(http)
      freeze
    end
  end
end
