# One cron tick: refresh Combinations queried inside the relevancy window.
# Asks the Engine client per batch. The client spends the cron Pause action
# and the shared breaker. This job does not check either, and it does not
# count a send the client refused.
class SweepCombinations
  def initialize(
    engine: EngineClient.for_sweep,
    settings: Pricing::Settings.current
  )
    @engine = engine
    @settings = settings
  end

  def self.call(**deps)
    new(**deps).call
  end

  def call
    relevant = relevant_combinations(@settings.relevancy_minutes)
    combination_ids = relevant.map(&:id)

    if relevant.empty?
      Rails.logger.info(
        "sweep skipped: no relevant combinations",
        relevant_count: 0,
        combination_ids: combination_ids
      )
      return
    end

    case send_batches(relevant)
    when EngineClient::Errors::BUDGET_SPENT
      Rails.logger.warn(
        "sweep stopped: cron rate limited",
        relevant_count: relevant.size,
        combination_ids: combination_ids
      )
    when EngineClient::Errors::UNAVAILABLE
      Rails.logger.error(
        "sweep stopped: breaker open",
        relevant_count: relevant.size,
        combination_ids: combination_ids
      )
    when nil
      Rails.logger.info(
        "sweep completed",
        relevant_count: relevant.size,
        combination_ids: combination_ids
      )
    end
  end

  private

  def relevant_combinations(relevancy_minutes)
    window_start = Time.current - relevancy_minutes.minutes
    Combination.where(last_queried_at: window_start..).order(:id).to_a
  end

  # Returns the error that stops the tick, or nil when the tick finishes the set.
  # A spent budget and an open breaker stop the tick. Another failure retries
  # that batch once.
  def send_batches(relevant)
    relevant.each_slice(@settings.batch_size) do |batch|
      stored = false
      last_failure = nil

      (0..@settings.retries_per_batch).each do
        result = @engine.list_rates(
          batch,
          timeout_seconds: @settings.cron_timeout_seconds,
          request_id: nil
        )

        if result.success?
          store_rates(batch, result.value)
          stored = true
          break
        end

        case result.error
        when EngineClient::Errors::BUDGET_SPENT, EngineClient::Errors::UNAVAILABLE
          return result.error
        end

        last_failure = result
        Rails.logger.warn(
          "sweep batch attempt failed",
          code: result.code,
          combination_ids: batch.map(&:id)
        )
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

  def store_rates(batch, rates)
    by_key = batch.index_by { |combination| [combination.period, combination.hotel, combination.room] }
    rates.each do |entry|
      combination = by_key[[entry.period, entry.hotel, entry.room]]
      next unless combination

      store_rate(combination, entry.rate)
    end
  end

  def store_rate(combination, rate)
    combination.calculations.create!(rate: rate, calculated_at: Time.current.utc)
  end
end
