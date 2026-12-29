# frozen_string_literal: true

module Rail0
  # Raised when the gateway's address answers a success (2xx) that is not what the call
  # expects: HTML or broken JSON, an object where a list belongs, a payment without its
  # +id+. Something between the client and the gateway usually answered in its place.
  #
  # Not an {ApiError}, which is the gateway saying no: here nothing reliable was said. For
  # a write the operation may have been carried out all the same. Never retried.
  #
  # The message never quotes the body, which may hold a token or a secret.
  class UnexpectedResponseError < StandardError
    # @!attribute [r] status
    #   @return [Integer] HTTP status code.
    # @!attribute [r] http_method
    #   @return [String] "GET", "POST", …
    # @!attribute [r] path
    #   @return [String] The path requested, without its query string.
    attr_reader :status, :http_method, :path

    # @param reason [String] What was wrong with the body, without quoting it.
    def initialize(status:, http_method:, path:, reason:)
      @status      = status
      @http_method = http_method.to_s.upcase
      @path        = path.to_s.split("?", 2).first
      message = "unexpected response to #{@http_method} #{@path} (HTTP #{status}): #{reason}"
      unless @http_method == "GET"
        message += ". The operation may have been carried out: read the resource back before repeating it"
      end
      super(message)
    end
  end
end
