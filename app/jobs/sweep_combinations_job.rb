# Recurring refresh tick. Ticket 08 wires the schedule; ticket 09 chooses
# which Combinations to send and talks to the Engine.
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
