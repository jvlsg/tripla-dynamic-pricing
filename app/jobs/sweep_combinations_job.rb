# Recurring refresh tick. Loads recently queried Combinations and refreshes
# them through the shared Engine budget and breaker.
class SweepCombinationsJob < ApplicationJob
  queue_as :default

  def perform
    settings = Pricing::Settings.current
    window_start = Time.current - settings.relevancy_minutes.minutes
    combination_ids = Combination.where(last_queried_at: window_start..).order(:id).pluck(:id)
    Rails.logger.info(
      "scheduled sweep run",
      refresh_interval_minutes: settings.refresh_interval_minutes,
      combination_ids: combination_ids
    )
    SweepCombinations.call
  end
end
