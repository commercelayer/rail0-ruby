# frozen_string_literal: true

module Rail0
  # Raised by the +wait_until_settled+ helpers when the deadline passes first. It says
  # nothing about the operation, which may still complete.
  class WaitTimeoutError < StandardError
    # @!attribute [r] id
    #   @return [String] The payment or payout waited for.
    # @!attribute [r] last
    #   @return [Hash, nil] The last record read, nil when no read succeeded.
    attr_reader :id, :last

    def initialize(kind:, id:, timeout:, last:)
      @id   = id
      @last = last
      super("#{kind} #{id} had not settled after #{timeout} s. The operation may still complete: " \
            "read the #{kind} again before repeating it")
    end
  end
end
