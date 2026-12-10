# Allowlist failures from CatalogClient. One code. The message names period,
# then hotel, then room. Hotel and room messages do not list the current
# values, because those allowlists can grow past the seed.
module CatalogClient::Errors
  INVALID_PARAMETER = Result::Error.new(code: "invalid_parameter", message: nil)

  def self.invalid_period(periods)
    "Invalid period. Must be one of: #{periods.join(', ')}."
  end

  INVALID_HOTEL = "Invalid hotel."
  INVALID_ROOM = "Invalid room."
end
