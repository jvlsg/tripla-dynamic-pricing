# Asks the Engine for rates. The caller chooses the timeout and which Pause
# action this client spends. The shared breaker and that budget live here:
# the client either posts or returns a failure. Callers branch on the Result.
#
# A success is always a list of rates. Each amount is an integer. A string of
# digits is accepted as that integer. One invalid entry fails the whole call.
class EngineClient
  Rate = Data.define(:period, :hotel, :room, :rate)

  # Timeouts are a late or absent response. Everything else that never yields
  # an HTTP status is a connection failure.
  TIMEOUTS = [Timeout::Error, Errno::ETIMEDOUT].freeze
  CONNECTION_ERRORS = [
    SocketError,
    EOFError,
    Errno::ECONNREFUSED,
    Errno::ECONNRESET,
    Errno::EHOSTUNREACH,
    Errno::ENETUNREACH,
    Errno::EPIPE,
    Errno::ECONNABORTED,
    OpenSSL::SSL::SSLError
  ].freeze

  def self.for_miss
    new(rate_limiter: CalculationMissRateLimiter.current)
  end

  def self.for_sweep
    new(rate_limiter: CalculationCronRateLimiter.current)
  end

  def initialize(
    base_url: ENV["RATE_API_URL"],
    token: ENV["RATE_API_TOKEN"],
    breaker: EngineBreaker.current,
    rate_limiter:
  )
    @base_url = required(base_url, "RATE_API_URL")
    @token = required(token, "RATE_API_TOKEN")
    @breaker = breaker
    @rate_limiter = rate_limiter
  end

  # One Combination or several. Success holds a list of rates. An open breaker,
  # including one that opens as this send starts, posts nothing and does not
  # count. A spent budget is the same kind of refusal.
  def list_rates(combinations, timeout_seconds:, request_id: nil)
    attributes = build_engine_attributes_for(combinations)
    raise ArgumentError, "at least one combination is required" if attributes.empty?

    unavailable = EngineErrors::UNAVAILABLE.failure(request_id:)
    return unavailable if @breaker.open?
    return EngineErrors::BUDGET_SPENT.failure(request_id:) if @rate_limiter.rate_limited?

    @breaker.run(on_red: unavailable) do
      @rate_limiter.record_send
      request_rates(attributes, timeout_seconds, request_id)
    end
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

  def request_rates(attributes, timeout_seconds, request_id)
    Rails.logger.info(
      "EngineClient.request_rates",
      attributes: attributes,
      timeout_seconds: timeout_seconds,
      request_id: request_id,
      rate_limiter: @rate_limiter.class.name
    )
    response = post(attributes, timeout_seconds)
    log_response(response, request_id)
    rates_result(response, request_id, attributes)
  rescue *TIMEOUTS => error
    log_transport("engine timeout", error, request_id)
    EngineErrors::TIMEOUT.failure(request_id:)
  rescue *CONNECTION_ERRORS => error
    log_transport("engine connection failed", error, request_id)
    EngineErrors::INTERNAL_ERROR.failure(request_id:)
  rescue JSON::ParserError => error
    log_transport("engine response unreadable", error, request_id)
    EngineErrors::INTERNAL_ERROR.failure(request_id:)
  end

  def post(attributes, timeout_seconds)
    # One attempt per call. Net::HTTP retries idempotent methods unless
    # max_retries is 0. A pricing POST stays a single Engine request.
    HTTParty.post(
      pricing_url,
      body: { attributes: attributes }.to_json,
      headers: {
        "Content-Type" => "application/json",
        "token" => @token
      },
      timeout: coerce_timeout(timeout_seconds),
      max_retries: 0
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

  # Every entry has to be a rate. One bad entry fails the call. A request for
  # one Combination whose rates name some other triple fails the same way.
  # A shorter list of valid rates is still a success.
  def rates_result(response, request_id, attributes)
    return EngineErrors::INTERNAL_ERROR.failure(request_id:) unless response.success?

    body = response.parsed_response
    return EngineErrors::INTERNAL_ERROR.failure(request_id:) unless body.is_a?(Hash) && body["rates"].is_a?(Array)
    return EngineErrors::INTERNAL_ERROR.failure(request_id:) if body["rates"].empty?

    rates = []
    body["rates"].each do |entry|
      rate = rate_from(entry)
      return EngineErrors::INTERNAL_ERROR.failure(request_id:) if rate.nil?

      rates << rate
    end

    if attributes.one? && rates.none? { |rate| names?(rate, attributes.first) }
      return EngineErrors::INTERNAL_ERROR.failure(request_id:)
    end

    Result.success(rates)
  end

  def rate_from(entry)
    return unless entry.is_a?(Hash)

    period, hotel, room, amount = entry.values_at("period", "hotel", "room", "rate")
    return if blank?(period) || blank?(hotel) || blank?(room)

    parsed = integer_amount(amount)
    return if parsed.nil?

    Rate.new(period: period, hotel: hotel, room: room, rate: parsed)
  end

  def blank?(value)
    value.nil? || (value.is_a?(String) && value.strip.empty?)
  end

  # A string of digits becomes that integer. A float, a blank, or trailing junk does not.
  def integer_amount(value)
    case value
    when Integer
      value unless value.negative?
    when String
      Integer(value, 10) if value.match?(/\A\d+\z/)
    end
  end

  def names?(rate, triple)
    rate.period == triple[:period] && rate.hotel == triple[:hotel] && rate.room == triple[:room]
  end

  # One line per response. The status and reason phrase are the signal; the body is not.
  def log_response(response, request_id)
    fields = { http_status: response.code.to_i, reason: response.message.to_s }
    fields[:request_id] = request_id if request_id
    if response.success?
      Rails.logger.info("engine response", **fields)
    else
      Rails.logger.warn("engine response", **fields)
    end
  end

  def log_transport(message, error, request_id)
    fields = { error_class: error.class.name }
    fields[:request_id] = request_id if request_id
    Rails.logger.warn(message, **fields)
  end
end
