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

    result = PricingService.new(**SUMMER, request_id: "req", engine: engine).call

    assert result.success?
    assert_equal [[SUMMER, Pricing::Settings.current.sync_timeout_seconds, "req"]], calls
    assert_equal 15_000, result.value.rate
  end
end
