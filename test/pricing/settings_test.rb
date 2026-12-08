require "test_helper"

class Pricing::SettingsTest < ActiveSupport::TestCase
  test "defaults cover the caps and the interval, and an environment value overrides a knob" do
    defaults = Pricing::Settings.load({})

    assert_equal 800, defaults.cron_pause_cap
    assert_equal 200, defaults.miss_pause_cap
    assert_equal 4, defaults.refresh_interval_minutes
    assert_equal 1, defaults.retries_per_batch
    assert defaults.frozen?

    assert_equal 10, Pricing::Settings.load("BATCH_SIZE" => "10").batch_size
    assert_equal 2, Pricing::Settings.load("RETRIES_PER_BATCH" => "2").retries_per_batch
  end

  test "caps that sum past 1000 are refused" do
    assert_raises(Pricing::Settings::Invalid) do
      Pricing::Settings.load("CRON_PAUSE_CAP" => "801", "MISS_PAUSE_CAP" => "200")
    end
  end

  test "the booted process uses the settings loaded at boot" do
    assert_same Rails.application.config.x.pricing, Pricing::Settings.current
  end
end
