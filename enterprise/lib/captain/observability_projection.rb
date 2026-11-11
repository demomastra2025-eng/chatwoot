# frozen_string_literal: true

# Apply at the output boundary so nested payloads and aggregate model keys follow the same contract.
module Captain::ObservabilityProjection
  TECHNICAL_KEY = /(?:\A|[_.])(?:models?|providers?)(?:\z|[_.])/i
  PROVIDER_METRIC_KEY = /\A(?:max_)?provider_failure_(?:count|rate)\z/

  def self.technical_key?(key)
    key.to_s.match?(TECHNICAL_KEY) && !key.to_s.match?(PROVIDER_METRIC_KEY)
  end

  def self.call(value, platform: false)
    return value if platform

    case value
    when Hash
      value.each_with_object({}) do |(key, child), result|
        next if technical_key?(key)

        result[key] = call(child)
      end
    when Array
      value.map { |child| call(child) }
    else
      value
    end
  end
end
