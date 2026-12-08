# Recurring refresh tick. Loads recently queried Combinations and refreshes
# them through the shared Engine budget and breaker.
class SweepCombinationsJob < ApplicationJob
  queue_as :default

  def perform
    interval = Pricing::Settings.current.refresh_interval_minutes
    Rails.logger.info(
      "scheduled sweep run",
      refresh_interval_minutes: interval
    )
    SweepCombinations.call
  end
end
