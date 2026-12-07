# One cron tick: refresh Combinations queried inside the relevancy window.
# Shares the Engine breaker with the miss path; spends the cron Pause budget.
class SweepCombinations
  def initialize(
    engine: EngineClient.new,
    breaker: EngineBreaker.current,
    rate_limiter: CalculationCronRateLimiter.current,
    settings: Pricing::Settings.current
  )
    @engine = engine
    @breaker = breaker
    @rate_limiter = rate_limiter
    @settings = settings
  end

  def self.call(**deps)
    new(**deps).call
  end

  def call
    relevant = relevant_combinations(@settings.relevancy_minutes)
    stopped_by = nil

    if @breaker.open?
      stopped_by = "breaker"
    elsif relevant.empty?
      stopped_by = nil
    else
      stopped_by = send_batches(relevant)
    end

    Rails.logger.info(
      "sweep tick",
      relevant_count: relevant.size,
      stopped_by: stopped_by
    )
  end

  private

  def relevant_combinations(relevancy_minutes)
    window_start = Time.current - relevancy_minutes.minutes
    Combination.where(last_queried_at: window_start..).order(:id).to_a
  end

  # Returns "breaker", "cron_cap", or nil when the tick finishes the set.
  def send_batches(relevant)
    relevant.each_slice(@settings.batch_size) do |batch|
      return "cron_cap" if @rate_limiter.rate_limited?

      result = post_batch(batch)
      return "breaker" if result.nil?

      if result.failure?
        Rails.logger.warn("sweep batch failed", code: result.code)
        return "cron_cap" if @rate_limiter.rate_limited?

        retry_result = post_batch(batch)
        return "breaker" if retry_result.nil?

        if retry_result.failure?
          Rails.logger.warn("sweep batch retry failed", code: retry_result.code)
        else
          store_rates(batch, retry_result.value)
        end
      else
        store_rates(batch, result.value)
      end
    end

    nil
  end

  # Nil when the shared breaker short-circuits. Otherwise the Engine Result.
  def post_batch(batch)
    @breaker.run do
      @rate_limiter.record_send
      @engine.fetch(batch, timeout_seconds: @settings.cron_timeout_seconds, request_id: nil)
    end
  end

  def store_rates(batch, value)
    if value.is_a?(String)
      store_rate(batch.first, value)
      return
    end

    by_key = batch.index_by { |combination| [combination.period, combination.hotel, combination.room] }
    Array(value).each do |entry|
      combination = by_key[[entry.period, entry.hotel, entry.room]]
      next unless combination

      store_rate(combination, entry.rate)
    end
  end

  def store_rate(combination, rate)
    parsed = Integer(rate, exception: false)
    return if parsed.nil?

    combination.calculations.create!(rate: parsed, calculated_at: Time.current.utc)
  end
end
