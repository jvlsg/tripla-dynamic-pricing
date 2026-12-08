# Recurring refresh tick scheduled by Solid Queue. Logs each run with the
# configured refresh interval.
class SweepCombinationsJob < ApplicationJob
  queue_as :default

  def perform
    interval = Pricing::Settings.current.refresh_interval_seconds
    Rails.logger.info(
      "scheduled sweep run",
      refresh_interval_seconds: interval
    )
  end
end

