# frozen_string_literal: true

module Rail0
  # @!visibility private
  # BigDecimal is Ruby's money type, but its +to_s+ and +to_json+ are scientific notation
  # ("0.501e2"), which the gateway refuses. It is written as a plain decimal instead.
  module Amount
    module_function

    # @return [Object] a plain decimal String for a BigDecimal, anything else unchanged.
    def plain(value)
      # `defined?`: a caller without the bigdecimal gem cannot be holding one.
      defined?(BigDecimal) && value.is_a?(BigDecimal) ? value.to_s("F") : value
    end

    # The +amount+ of a request body in that form; the caller's Hash is not modified.
    def plain_in(body)
      return body unless body.is_a?(Hash)

      body.to_h { |k, v| [k, k.to_s == "amount" ? plain(v) : v] }
    end
  end
end
