# frozen_string_literal: true

module Rail0
  # @!visibility private
  # Why an optional signing gem did not load, in words that lead to the fix.
  module EthGem
    module_function

    # @param missing [String] the message for a gem that is not installed.
    def load_error_message(error, missing)
      return missing unless error.is_a?(Gem::ConflictError)

      "#{error.message}. The gems are installed, but another version of one they need was loaded first: " \
        "run under Bundler, or require \"rail0\" before anything that loads it."
    end
  end
end
