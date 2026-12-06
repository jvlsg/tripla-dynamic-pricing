# POSTs combinations to the Engine. The base URL and token are read when the
# client is built. The caller chooses the timeout in seconds. Each call is one POST.
class EngineClient
  Rate = Data.define(:period, :hotel, :room, :rate)

  # Roughly analogous to a Kotlin Data class. But this is immutable.
  class Result
    attr_reader :rates, :code, :error

    def initialize(rates:, code:, error: nil)
      @rates = rates
      @code = code
      @error = error
    end

    def success?
      error.nil?
    end

    def rate_for(period:, hotel:, room:)
      rates.find { |entry| entry.period == period && entry.hotel == hotel && entry.room == room }&.rate
    end
  end

  def initialize(base_url: ENV["RATE_API_URL"], token: ENV["RATE_API_TOKEN"])
    @base_url = required(base_url, "RATE_API_URL")
    @token = required(token, "RATE_API_TOKEN")
  end

  def fetch(combinations, timeout_seconds:)
    #Builds the attributes for the Engine request
    attributes = build_engine_attributes_for(combinations)
    raise ArgumentError, "at least one combination is required" if attributes.empty?

    response = post(attributes, timeout_seconds)
    build_result(response)
  end

  private

  def required(value, name)
    stripped = value.to_s.strip
    raise ArgumentError, "#{name} is required" if stripped.empty?

    stripped
  end

  def build_engine_attributes_for(combinations)
    list = combinations.is_a?(Hash) ? [combinations] : Array(combinations)
    list.map { |combination| triple(combination) }
  end

  def triple(combination)
    period, hotel, room = if combination.is_a?(Hash)
      [
        combination[:period] || combination["period"],
        combination[:hotel] || combination["hotel"],
        combination[:room] || combination["room"]
      ]
    else
      [combination.period, combination.hotel, combination.room]
    end

    { period: period, hotel: hotel, room: room }
  end

  def post(attributes, timeout_seconds)
    HTTParty.post(
      pricing_url,
      body: { attributes: attributes }.to_json,
      headers: {
        "Content-Type" => "application/json",
        "token" => @token
      },
      timeout: coerce_timeout(timeout_seconds)
    )
  end

  def pricing_url
    "#{@base_url.chomp("/")}/pricing"
  end

  def coerce_timeout(timeout_seconds)
    raise ArgumentError, "timeout_seconds is required" if timeout_seconds.nil?

    value = timeout_seconds.is_a?(Numeric) ? timeout_seconds.to_f : Float(timeout_seconds)
    raise ArgumentError, "timeout_seconds must be positive" unless value.positive?

    value
  end

  def build_result(response)
    unless response.success?
      return Result.new(rates: [], code: response.code.to_i, error: error_message(response))
    end

    body = response.parsed_response
    unless body.is_a?(Hash) && body["rates"].is_a?(Array)
      return Result.new(rates: [], code: response.code.to_i, error: "Engine response did not include rates")
    end

    Result.new(rates: rates_from(body["rates"]), code: response.code.to_i)
  end

  def rates_from(entries)
    entries.filter_map do |entry|
      next unless entry.is_a?(Hash)

      period, hotel, room, rate = entry.values_at("period", "hotel", "room", "rate")
      next if period.nil? || hotel.nil? || room.nil? || rate.nil?

      Rate.new(period: period, hotel: hotel, room: room, rate: rate.is_a?(String) ? rate : rate.to_s)
    end
  end

  def error_message(response)
    body = response.parsed_response
    message = body["error"] if body.is_a?(Hash)
    message = body if message.nil? && body.is_a?(String)
    message.to_s.strip.empty? ? "Engine request failed (#{response.code})" : message
  end
end
