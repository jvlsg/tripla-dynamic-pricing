# POSTs combinations to the Engine. The base URL and token are read when the
# client is built. The caller chooses the timeout in seconds. Each call is one POST.
#
# A finished call is the shared Result. One combination yields that rate string.
# Several yield the rates. A timeout or a transport failure is a Failure; the
# HTTP status stays in the log, not on that object.
class EngineClient
  Rate = Data.define(:period, :hotel, :room, :rate)

  MESSAGES = {
    "engine_timeout" => "The pricing model did not respond in time.",
    "engine_error" => "The pricing model could not calculate a rate for this request."
  }.freeze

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

  def self.failure(code, request_id)
    ::Result.failure(code: code, message: MESSAGES.fetch(code), request_id: request_id)
  end

  def initialize(base_url: ENV["RATE_API_URL"], token: ENV["RATE_API_TOKEN"])
    @base_url = required(base_url, "RATE_API_URL")
    @token = required(token, "RATE_API_TOKEN")
  end

  def fetch(combinations, timeout_seconds:, request_id: nil)
    attributes = build_engine_attributes_for(combinations)
    raise ArgumentError, "at least one combination is required" if attributes.empty?

    response = post(attributes, timeout_seconds)
    log_response(response, request_id)
    build_result(response, request_id, single: attributes.one?)
  rescue *TIMEOUTS => error
    log_transport("engine timeout", error, request_id)
    self.class.failure("engine_timeout", request_id)
  rescue *CONNECTION_ERRORS => error
    log_transport("engine connection failed", error, request_id)
    self.class.failure("engine_error", request_id)
  rescue JSON::ParserError => error
    log_transport("engine response unreadable", error, request_id)
    self.class.failure("engine_error", request_id)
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

  def build_result(response, request_id, single:)
    return self.class.failure("engine_error", request_id) unless response.success?

    body = response.parsed_response
    return self.class.failure("engine_error", request_id) unless body.is_a?(Hash) && body["rates"].is_a?(Array)

    rates = rates_from(body["rates"])
    return ::Result.success(rates) unless single
    return self.class.failure("engine_error", request_id) unless rates.one?

    ::Result.success(rates.first.rate)
  end

  def rates_from(entries)
    entries.filter_map do |entry|
      next unless entry.is_a?(Hash)

      period, hotel, room, rate = entry.values_at("period", "hotel", "room", "rate")
      next if period.nil? || hotel.nil? || room.nil? || rate.nil?

      Rate.new(period: period, hotel: hotel, room: room, rate: rate.is_a?(String) ? rate : rate.to_s)
    end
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
