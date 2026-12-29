# frozen_string_literal: true

require "json"

module Rail0
  # @!visibility private
  # Reads a body and says whether it is what the call expects. A 2xx is not proof of
  # success: a proxy can answer 200 with a page of its own, and handing that back as a
  # payment, or as an empty list, hides that nobody knows what happened.
  module ResponseBody
    # Raised with the reason only; {Request} adds the call and never the body.
    class Mismatch < StandardError; end

    module_function

    # @param raw [String, nil] The body, nil or blank on a 204.
    # @param expect [Symbol] +:object+, +:array+, or +:nothing+ (a 204, though JSON is accepted).
    # @param key [Symbol, nil] A field the gateway always sends on this route.
    def read(raw, expect:, key: nil)
      blank = raw.nil? || raw.strip.empty?
      data  = blank ? nil : parse(raw)
      case expect
      when :array  then raise Mismatch, "expected a JSON array" unless data.is_a?(Array)
      when :object then check_object(data, key)
      end
      data
    end

    # The parsed body of an error answer, or nil when it is not JSON.
    def read_error(raw)
      JSON.parse(raw, symbolize_names: true)
    rescue JSON::ParserError, EncodingError, TypeError
      nil
    end

    def parse(raw)
      JSON.parse(raw, symbolize_names: true)
    rescue JSON::ParserError, EncodingError
      raise Mismatch, "the body is not valid JSON"
    end

    def check_object(data, key)
      raise Mismatch, "expected a JSON object" unless data.is_a?(Hash)
      return if key.nil?

      value = data[key]
      raise Mismatch, "the object has no `#{key}`" unless value.is_a?(String) && !value.strip.empty?
    end
  end
end
