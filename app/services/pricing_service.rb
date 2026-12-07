# Decides the current Calculation for one pricing query.
# A valid query with nothing current sends one triple and stores the rate,
# unless the shared breaker is open or the shared miss budget is already spent.
# Concurrent misses for one Combination share one Redis lock.
class PricingService
  RATE_PENDING = "No current rate for this room yet. It is queued for the next refresh."
  ENGINE_UNAVAILABLE = "The pricing model is temporarily unavailable, so no new rate was requested."

  def initialize(
    period:, hotel:, room:, request_id:,
    catalog: CatalogClient.new,
    engine: EngineClient.new,
    calculation_miss_lock: CalculationMissLock.new,
    rate_limiter: CalculationMissRateLimiter.current,
    breaker: EngineBreaker.current
  )
    @period = period
    @hotel = hotel
    @room = room
    @request_id = request_id
    @catalog = catalog
    @engine = engine
    @calculation_miss_lock = calculation_miss_lock
    @rate_limiter = rate_limiter
    @breaker = breaker
  end

  # Failure for a bad query or a failed send. Success holds the Calculation
  # that was served or just stored.
  def call
    return complete(missing_parameter) if missing?

    checked = @catalog.validate(period: @period, hotel: @hotel, room: @room, request_id: @request_id)
    return complete(checked) if checked.failure?

    combination = Combination.find_by!(period: @period, hotel: @hotel, room: @room)
    now = Time.current
    combination.update!(last_queried_at: now)

    calculation = combination.current_calculation(now)
    return complete(Result.success(calculation)) if calculation

    fetch_from_engine(combination)
  end

  # Newest stored Calculation that is no longer current. Nil when none is stored.
  def last_expired_rate
    combination = Combination.find_by(period: @period, hotel: @hotel, room: @room)
    return if combination.nil?

    combination.calculations
      .where(expires_at: ..Time.current)
      .order(calculated_at: :desc, id: :desc)
      .first
  end

  # Seconds of cool-off still left on the shared breaker.
  def circuit_breaker_retry_after
    @breaker.retry_after
  end

  private

  def missing?
    @period.blank? || @hotel.blank? || @room.blank?
  end

  def missing_parameter
    Result.failure(
      code: "missing_parameter",
      message: "Missing required parameters: period, hotel, and room.",
      request_id: @request_id
    )
  end

  # The stamp above is left in place when this send fails, the breaker is open,
  # or the budget blocks it. An open breaker sends nothing and spends no miss token.
  # The winner sends once. Waiters already blocked on this Combination share that outcome.
  def fetch_from_engine(combination)
    return unavailable(combination) if @breaker.open?
    return blocked_miss(combination) if @rate_limiter.rate_limited?

    @calculation_miss_lock.try_acquire(combination, request_id: @request_id) do
      fetch_and_store(combination)
    end
  end

  # A Calculation stored since the freshness read is served without a second POST.
  # The winner checks the budget again so a token spent while waiting is not sent.
  # The send itself goes through the breaker, so a failure counts and a success clears it.
  def fetch_and_store(combination)
    current = combination.current_calculation(Time.current)
    return Result.success(current) if current
    return blocked_miss(combination) if @rate_limiter.rate_limited?

    result = @breaker.run do
      @rate_limiter.record_send
      @engine.fetch(
        { period: @period, hotel: @hotel, room: @room },
        timeout_seconds: Pricing::Settings.current.sync_timeout_seconds,
        request_id: @request_id
      )
    end
    return unavailable(combination) unless result

    stored = result.success? ? store_rate(combination, result.value) : result
    log_miss(stored)
    stored
  end

  # calculated_at is when this Service accepts the response. The model sets expires_at.
  def store_rate(combination, rate)
    parsed = Integer(rate, exception: false)
    return engine_error if parsed.nil?

    calculation = combination.calculations.create!(rate: parsed, calculated_at: Time.current.utc)
    Result.success(calculation)
  end

  def engine_error
    EngineClient.failure("engine_error", @request_id)
  end

  def blocked_miss(combination)
    Rails.logger.info(
      "blocked pricing miss",
      period: combination.period,
      hotel: combination.hotel,
      room: combination.room,
      code: "rate_pending"
    )
    Result.failure(code: "rate_pending", message: RATE_PENDING, request_id: @request_id)
  end

  def unavailable(combination)
    Rails.logger.info(
      "short-circuited pricing miss",
      period: combination.period,
      hotel: combination.hotel,
      room: combination.room,
      code: "engine_unavailable"
    )
    Result.failure(code: "engine_unavailable", message: ENGINE_UNAVAILABLE, request_id: @request_id)
  end

  def complete(result)
    log_outcome(result)
    result
  end

  def log_outcome(result)
    fields = { period: @period, hotel: @hotel, room: @room }
    if result.failure?
      Rails.logger.info("rejected pricing query", **fields, code: result.code)
    else
      Rails.logger.info("served calculation", **fields)
    end
  end

  # One line for the miss. The client already logged the HTTP status.
  def log_miss(result)
    fields = { period: @period, hotel: @hotel, room: @room }
    if result.failure?
      Rails.logger.warn("pricing miss failed", **fields, code: result.code)
    else
      Rails.logger.info("stored calculation", **fields)
    end
  end
end
