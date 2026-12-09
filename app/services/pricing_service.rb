# Core logic for Pricing. Manipulates the Calculation and Combination models to serve a rate.
class PricingService
  def initialize(
    period:, hotel:, room:, request_id:,
    catalog: CatalogClient.new,
    engine: EngineClient.for_miss,
    calculation_miss_lock: CalculationMissLock.new
  )
    @period = period
    @hotel = hotel
    @room = room
    @request_id = request_id
    @catalog = catalog
    @engine = engine
    @calculation_miss_lock = calculation_miss_lock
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

  private

  def missing?
    @period.blank? || @hotel.blank? || @room.blank?
  end

  def missing_parameter
    PricingErrors::MISSING_PARAMETER.failure(request_id: @request_id)
  end

  # The stamp above is left in place when this ask fails. The winner re-reads
  # freshness, then asks the client. The lock hold itself does not send.
  def fetch_from_engine(combination)
    @calculation_miss_lock.try_acquire(combination, request_id: @request_id) do
      fetch_and_store(combination)
    end
  end

  def fetch_and_store(combination)
    # This request may already have cached "no row" before the lock was free.
    # Another request can commit a Calculation in between. Read past that cache.
    current = ActiveRecord::Base.uncached { combination.current_calculation(Time.current) }
    if current
      Rails.logger.info(
        "pricing miss already fresh",
        request_id: @request_id,
        combination_id: combination.id,
        period: combination.period,
        hotel: combination.hotel,
        room: combination.room,
        calculation_id: current.id
      )
      return Result.success(current)
    end

    result = @engine.list_rates(
      { period: @period, hotel: @hotel, room: @room },
      timeout_seconds: Pricing::Settings.current.sync_timeout_seconds,
      request_id: @request_id
    )
    apply_client_result(combination, result)
  end

  # budget_spent is the client's refusal, not an HTTP code. A success list
  # that does not name this Combination is engine_error, and nothing is stored.
  def apply_client_result(combination, result)
    if result.failure?
      case result.error
      when EngineErrors::BUDGET_SPENT
        return blocked_miss(combination)
      when EngineErrors::UNAVAILABLE
        log_short_circuit(combination)
        return result
      else
        log_miss(result)
        return result
      end
    end

    match = result.value.find { |rate| names?(rate, combination) }
    stored = match ? store_rate(combination, match.rate) : engine_error
    log_miss(stored)
    stored
  end

  def names?(rate, combination)
    rate.period == combination.period && rate.hotel == combination.hotel && rate.room == combination.room
  end

  # calculated_at is when this Service accepts the response. The model sets expires_at.
  def store_rate(combination, rate)
    calculation = combination.calculations.create!(rate: rate, calculated_at: Time.current.utc)
    Result.success(calculation)
  end

  def engine_error
    EngineErrors::INTERNAL_ERROR.failure(request_id: @request_id)
  end

  def blocked_miss(combination)
    Rails.logger.info(
      "blocked pricing miss",
      period: combination.period,
      hotel: combination.hotel,
      room: combination.room,
      code: PricingErrors::RATE_PENDING.code
    )
    PricingErrors::RATE_PENDING.failure(request_id: @request_id)
  end

  def log_short_circuit(combination)
    Rails.logger.info(
      "short-circuited pricing miss",
      period: combination.period,
      hotel: combination.hotel,
      room: combination.room,
      code: EngineErrors::UNAVAILABLE.code
    )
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
