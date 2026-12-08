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

    if @breaker.open?
      Rails.logger.error(
        "sweep skipped: breaker open",
        relevant_count: relevant.size
      )
      return
    end

    if relevant.empty?
      Rails.logger.info(
        "sweep skipped: no relevant combinations",
        relevant_count: 0
      )
      return
    end

    case send_batches(relevant)
    when "cron_cap"
      Rails.logger.warn(
        "sweep stopped: cron cap",
        relevant_count: relevant.size
      )
    when "breaker"
      Rails.logger.error(
        "sweep stopped: breaker open",
        relevant_count: relevant.size
      )
    when nil
      Rails.logger.info(
        "sweep completed",
        relevant_count: relevant.size
      )
    end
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

      stored = false
      last_failure = nil

      (0..@settings.retries_per_batch).each do
        return "cron_cap" if @rate_limiter.rate_limited?

        result = post_batch(batch)
        case result
        when nil
          return "breaker"
        when Result::Failure
          last_failure = result
          Rails.logger.warn(
            "sweep batch attempt failed",
            code: result.code,
            combination_ids: batch.map(&:id)
          )
        when Result::Success
          store_rates(batch, result.value)
          stored = true
          break
        end
      end

      next if stored

      Rails.logger.warn(
        "sweep batch failed",
        code: last_failure&.code,
        combination_ids: batch.map(&:id),
        message: last_failure&.message
      )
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
