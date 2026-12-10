# Core logic for Pricing. Manipulates the Calculation and Combination models to serve a rate.
class PricingService
  def initialize(
    period:, hotel:, room:, request_id:,
    catalog: CatalogClient.new,
    engine: EngineClient.for_miss,
    calculation_miss_lock: PricingService::MissLock.new
  )
    @period = period
    @hotel = hotel
    @room = room
    @request_id = request_id
    @catalog = catalog
    @engine = engine
    @calculation_miss_lock = calculation_miss_lock
    @logger = PricingLogger.for(request_id:, period:, hotel:, room:)
  end

  # Gets the current Calculation for the given Combination.
  # Success holds the Calculation that was served or just stored.
  # Failure holds the error that occurred.
  def call
    return log_and_return(missing_parameter) if is_missing_params?

    # Validates the parameters against the catalog of valid rooms, hotels, and periods.
    checked = @catalog.validate(period: @period, hotel: @hotel, room: @room, request_id: @request_id)
    return log_and_return(checked) if checked.failure?

    combination = Combination.find_by!(period: @period, hotel: @hotel, room: @room)
    @logger = @logger.with(combination:)
    now = Time.current
    combination.update!(last_queried_at: now)

    calculation = combination.current_calculation(now)
    return log_and_return(Result.success(calculation)) if calculation

    fetch_from_engine(combination)
  end

  # Seconds until the breaker will allow another send. At least one.
  def circuit_breaker_retry_after
    EngineClient::Breaker.current.retry_after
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

  def is_missing_params?
    @period.blank? || @hotel.blank? || @room.blank?
  end

  def missing_parameter
    PricingService::Errors::MISSING_PARAMETER.failure(request_id: @request_id)
  end

  # Attempt to acquire the lock and fetch the Calculation from the Engine.
  def fetch_from_engine(combination)
    @calculation_miss_lock.try_acquire(combination, request_id: @request_id) do
      fetch_and_store(combination)
    end
  end

  def fetch_and_store(combination)
    # This request may already have cached "no row" before the lock was free.
    # Another request could have written a Calculation since.
    # Turn off the cache, and attempt to get the most recent Calculation.
    current = ActiveRecord::Base.uncached { combination.current_calculation(Time.current) }
    if current
      @logger.info("Found a fresh Calculation in the database", calculation_id: current.id)
      return Result.success(current)
    end

    # If no Calculation is found, call the Engine client to fetch a new one.
    result = @engine.list_rates(
      { period: @period, hotel: @hotel, room: @room },
      timeout_seconds: Pricing::Settings.current.sync_timeout_seconds,
      request_id: @request_id
    )
    apply_engine_result(combination, result)
  end


  def apply_engine_result(combination, result)
    if result.failure?
      case result.error
      when EngineClient::Errors::BUDGET_SPENT
        return blocked_miss
      when EngineClient::Errors::UNAVAILABLE
        @logger.info("short-circuited pricing miss", code: result.code)
        return result
      else
        @logger.warn("engine request failed", code: result.code)
        return result
      end
    end

    match = result.value.find { |rate| same_combination?(rate, combination) }
    # If the Engine didn't return a rate for this Combination, return an error.
    stored = match ? store_rate(combination, match.rate) : engine_error
    @logger.warn("pricing miss failed", code: stored.code) if stored.failure?
    @logger.info("stored calculation") if stored.success?

    stored
  end

  def same_combination?(rate, combination)
    rate.period == combination.period && rate.hotel == combination.hotel && rate.room == combination.room
  end

  # calculated_at is when this Service accepts the response. The model sets expires_at.
  def store_rate(combination, rate)
    calculation = combination.calculations.create!(rate: rate, calculated_at: Time.current.utc)
    Result.success(calculation)
  end

  def engine_error
    EngineClient::Errors::INTERNAL_ERROR.failure(request_id: @request_id)
  end

  def blocked_miss
    @logger.info("blocked pricing miss", code: PricingService::Errors::RATE_PENDING.code)
    PricingService::Errors::RATE_PENDING.failure(request_id: @request_id)
  end

  def log_and_return(result)
    if result.failure?
      @logger.info("rejected pricing query", code: result.code)
    else
      @logger.info("served calculation")
    end
    result
  end
end
