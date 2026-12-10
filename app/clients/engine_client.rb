# Client for the Engine service.
class EngineClient
  # A Rate is a single rate for a single Combination.
  # parse returns that Rate, or nil when the entry is not one.
  Rate = Data.define(:period, :hotel, :room, :rate) do
    def self.parse(entry)
      return unless entry.is_a?(Hash)

      period, hotel, room, amount = entry.values_at("period", "hotel", "room", "rate")
      parsed = integer_amount(amount)
      return if blank_or_nil?(period) || blank_or_nil?(hotel) || blank_or_nil?(room) || parsed.nil?

      new(period: period, hotel: hotel, room: room, rate: parsed)
    end

    def self.blank_or_nil?(value)
      value.nil? || (value.is_a?(String) && value.strip.empty?)
    end
    private_class_method :blank_or_nil?

    # A string of digits becomes that integer. A float, a blank, or trailing junk does not.
    def self.integer_amount(value)
      case value
      when Integer
        value unless value.negative?
      when String
        Integer(value, 10) if value.match?(/\A\d+\z/)
      end
    end
    private_class_method :integer_amount
  end

  # Container for the Engine's response.
  # Every entry has to be a rate. One bad entry fails the call.
  class EngineResponse
    def self.parse(response, request_id:)
      new(response, request_id:).to_result
    end

    def initialize(response, request_id:)
      @response = response
      @request_id = request_id
    end

    def to_result
      raw_rates = try_get_raw_rates
      return engine_error unless raw_rates

      rates = raw_rates.map { |entry| Rate.parse(entry) }
      return engine_error if rates.any?(&:nil?)

      Result.success(rates)
    end

    private

    def try_get_raw_rates
      return unless @response.success?

      body = @response.parsed_response
      return unless body.is_a?(Hash) && body["rates"].is_a?(Array)
      return if body["rates"].empty?

      body["rates"]
    end

    def engine_error
      EngineClient::Errors::INTERNAL_ERROR.failure(request_id: @request_id)
    end
  end
  private_constant :EngineResponse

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
    new(rate_limiter: EngineClient::MissRateLimiter.current)
  end

  def self.for_sweep
    new(rate_limiter: EngineClient::CronRateLimiter.current)
  end

  # The Breaker is shared between all Engine clients.
  # The Rate Limiter is configured by each caller.
  def initialize(
    base_url: ENV["RATE_API_URL"],
    token: ENV["RATE_API_TOKEN"],
    breaker: EngineClient::Breaker.current,
    rate_limiter:
  )
    @base_url = required(base_url, "RATE_API_URL")
    @token = required(token, "RATE_API_TOKEN")
    @breaker = breaker
    @rate_limiter = rate_limiter
  end

  # Queries the Engine for rates of the given Combinations.
  # Success holds a list of Rate objects.
  # Failure holds the error that occurred.
  def list_rates(combinations, timeout_seconds:, request_id: nil)
    attributes = build_engine_attributes_for(combinations)
    raise ArgumentError, "at least one combination is required" if attributes.empty?

    unavailable = EngineClient::Errors::UNAVAILABLE.failure(request_id:)
    return unavailable if @breaker.open?
    return EngineClient::Errors::BUDGET_SPENT.failure(request_id:) if @rate_limiter.rate_limited?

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
    logger = PricingLogger.for(request_id:)
    logger.info(
      "EngineClient.request_rates",
      timeout_seconds:,
      rate_limiter: @rate_limiter.class.name
    )
    response = post(attributes, timeout_seconds)
    log_response(logger, response)
    EngineResponse.parse(response, request_id:)
  rescue *TIMEOUTS => error
    logger.warn("engine timeout", error_class: error.class.name)
    EngineClient::Errors::TIMEOUT.failure(request_id:)
  rescue *CONNECTION_ERRORS => error
    logger.warn("engine connection failed", error_class: error.class.name)
    EngineClient::Errors::INTERNAL_ERROR.failure(request_id:)
  rescue JSON::ParserError => error
    logger.warn("engine response unreadable", error_class: error.class.name)
    EngineClient::Errors::INTERNAL_ERROR.failure(request_id:)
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

  # One line per response. The status and reason phrase are the signal; the body is not.
  def log_response(logger, response)
    fields = { http_status: response.code.to_i, reason: response.message.to_s }
    if response.success?
      logger.info("engine response", **fields)
    else
      logger.warn("engine response", **fields)
    end
  end
end
