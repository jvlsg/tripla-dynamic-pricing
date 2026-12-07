require "test_helper"

class Api::V1::PricingHistoryControllerTest < ActionDispatch::IntegrationTest
  SUMMER = { period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze

  test "a successful page is 200 with calculations and optional next_cursor" do
    page = PricingHistoryService::Page.new(
      calculations: [
        calculation_double(rate: 15_000, calculated_at: Time.utc(2026, 11, 29, 9, 0, 0)),
        calculation_double(rate: 14_000, calculated_at: Time.utc(2026, 11, 29, 8, 55, 0))
      ],
      next_cursor: "opaque"
    )

    with_history_service(Result.success(page)) do
      get api_v1_pricing_history_url, params: SUMMER
    end

    assert_response :ok
    body = JSON.parse(response.body)
    assert_equal(
      [
        { "rate" => "15000", "calculated_at" => "2026-11-29T09:00:00Z" },
        { "rate" => "14000", "calculated_at" => "2026-11-29T08:55:00Z" }
      ],
      body["calculations"]
    )
    assert_equal "opaque", body["next_cursor"]
    refute body["calculations"].first.key?("expires_at")
  end

  test "the last page omits next_cursor" do
    page = PricingHistoryService::Page.new(
      calculations: [calculation_double(rate: 15_000, calculated_at: Time.utc(2026, 11, 29, 9, 0, 0))],
      next_cursor: nil
    )

    with_history_service(Result.success(page)) do
      get api_v1_pricing_history_url, params: SUMMER
    end

    refute JSON.parse(response.body).key?("next_cursor")
  end

  test "parameter errors use the error envelope and never include last_expired_rate" do
    %w[missing_parameter invalid_parameter].each do |code|
      result = Result.failure(code:, message: "fixture #{code}", request_id: "req-#{code}")

      with_history_service(result) do
        get api_v1_pricing_history_url, params: SUMMER
      end

      assert_response :bad_request
      body = JSON.parse(response.body)
      assert_equal %w[code message request_id], body["error"].keys
      assert_equal [code, "fixture #{code}", "req-#{code}"], body["error"].values_at("code", "message", "request_id")
      refute body.key?("last_expired_rate")
    end
  end

  private

  def calculation_double(rate:, calculated_at:)
    Object.new.tap do |row|
      row.define_singleton_method(:rate) { rate }
      row.define_singleton_method(:calculated_at) { calculated_at }
    end
  end

  def with_history_service(result)
    service = Object.new
    service.define_singleton_method(:call) { result }
    PricingHistoryService.stub(:new, ->(*_args, **_kwargs) { service }) { yield }
  end
end
