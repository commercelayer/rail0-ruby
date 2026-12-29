# frozen_string_literal: true

require_relative "../request"
require_relative "../wait_timeout_error"

module Rail0
  module Resources
    # The polling loop behind +payments.wait_until_settled+ and +payouts.wait_until_settled+.
    module Settling
      # Failures of a READ that say nothing about the record, so the next read may succeed.
      TRANSIENT_ERRORS = (Request::ERRORS + [Errno::EHOSTUNREACH, Errno::ENETUNREACH]).freeze
      private_constant :TRANSIENT_ERRORS

      private

      # Reads the record until +settled+ says so, the first time immediately, and returns it.
      #
      # A network error, a 429 and a 5xx are waited out until the deadline; any other error is
      # raised at once. A pause is never longer than what is left, and a Retry-After that goes
      # past the deadline ends the wait there: reading earlier would only be refused again.
      #
      # @param kind [String] "payment" or "payout", for the message.
      # @param path [String] The record's path.
      # @param settled [#call] Told the record, answers whether the wait is over.
      def poll_until_settled(kind, id, path, timeout:, interval:, settled:)
        raise ArgumentError, "interval must be greater than 0" unless interval.positive?

        deadline = monotonic_now + timeout
        last     = nil
        loop do
          retry_after = nil
          begin
            # One attempt per read: the client's own retries would sleep past the deadline.
            last = http.get(path, key: :id, single_attempt: true)
            return last if settled.call(last)
          rescue *TRANSIENT_ERRORS
            nil
          rescue ApiError => e
            raise unless e.status == 429 || e.status >= 500

            retry_after = e.retry_after
          end

          pause = [interval, retry_after || 0].max
          left  = deadline - monotonic_now
          Kernel.sleep([pause, left].min) if left.positive?
          next if left.positive? && (retry_after.nil? || retry_after <= left)

          raise WaitTimeoutError.new(kind: kind, id: id, timeout: timeout, last: last)
        end
      end

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
