require "test_helper"

class PricingServiceTest < ActiveSupport::TestCase
  SUMMER = { period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze

  test "a miss sends one triple with the sync timeout and this request id" do
    calls = []
    engine = Object.new
    engine.define_singleton_method(:fetch) do |combinations, timeout_seconds:, request_id:|
      calls << [combinations, timeout_seconds, request_id]
      Result.success("15000")
    end
    events = []
    limiter = Object.new
    limiter.define_singleton_method(:rate_limited?) do
      events << :check
      false
    end
    limiter.define_singleton_method(:record_send) { events << :record }

    result = PricingService.new(**SUMMER, request_id: "req", engine: engine, rate_limiter: limiter).call

    assert result.success?
    assert_equal [[SUMMER, Pricing::Settings.current.sync_timeout_seconds, "req"]], calls
    assert_equal 15_000, result.value.rate
    assert_equal [:check, :check, :record], events
  end

  test "the winner does not send when the cap is spent under the lock" do
    events = []
    limiter = Object.new
    limiter.define_singleton_method(:rate_limited?) do
      events << :check
      events.count(:check) >= 2
    end
    limiter.define_singleton_method(:record_send) { events << :record }
    engine = Object.new
    engine.define_singleton_method(:fetch) { raise "engine was called" }

    result = PricingService.new(**SUMMER, request_id: "winner", engine: engine, rate_limiter: limiter).call

    assert_equal ["rate_pending", PricingService::RATE_PENDING, "winner"],
      [result.code, result.message, result.request_id]
    assert_equal [:check, :check], events
  end
end
