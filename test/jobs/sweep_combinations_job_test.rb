require "test_helper"
require "fugit"

class SweepCombinationsJobTest < ActiveSupport::TestCase
  test "an in-process run completes when no Combination is due" do
    Combination.update_all(last_queried_at: nil)

    assert_nothing_raised do
      SweepCombinationsJob.perform_now
    end
  end

  test "the suite uses an in-process Active Job adapter" do
    assert_includes %i[test inline], ActiveJob::Base.queue_adapter_name.to_sym
  end

  test "the recurring schedule uses the configured refresh interval" do
    path = Rails.root.join("config/recurring.yml")
    config = ActiveSupport::ConfigurationFile.parse(path)
    task = config.fetch(Rails.env).fetch("sweep_combinations")

    assert_equal "SweepCombinationsJob", task.fetch("class")
    minutes = Pricing::Settings.current.refresh_interval_minutes
    schedule = task.fetch("schedule")
    assert_equal "every #{minutes} minutes", schedule
    assert_instance_of Fugit::Cron, Fugit.parse(schedule)
  end
end

