require "test_helper"

class Api::V1::PricingControllerTest < ActionDispatch::IntegrationTest
  SUMMER = { period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze
  ENGINE = "http://rate-api.test/pricing"

  setup do
    @rate_api_url = ENV["RATE_API_URL"]
    @rate_api_token = ENV["RATE_API_TOKEN"]
    ENV["RATE_API_URL"] = "http://rate-api.test"
    ENV["RATE_API_TOKEN"] = "test-token"
  end

  teardown do
    ENV["RATE_API_URL"] = @rate_api_url
    ENV["RATE_API_TOKEN"] = @rate_api_token
    WebMock.reset!
  end

  test "a rejected query returns the error envelope and does not stamp" do
    get api_v1_pricing_url, params: SUMMER.merge(hotel: " ")
    assert_response :bad_request
    missing = JSON.parse(response.body)

    get api_v1_pricing_url, params: { period: "Nope", hotel: "Nope", room: "Nope" }
    assert_response :bad_request
    invalid = JSON.parse(response.body)

    assert_equal %w[code message request_id], missing["error"].keys
    assert_equal ["missing_parameter", "Missing required parameters: period, hotel, and room."], missing["error"].values_at("code", "message")
    assert_equal %w[code message request_id], invalid["error"].keys
    assert_equal(
      ["invalid_parameter", "Invalid period. Must be one of: Summer, Autumn, Winter, Spring. Invalid hotel. Invalid room."],
      invalid["error"].values_at("code", "message")
    )
    refute_equal missing["error"]["request_id"], invalid["error"]["request_id"]
    refute missing.key?("last_expired_rate")
    refute invalid.key?("last_expired_rate")
    assert_nil Combination.find_by!(SUMMER).last_queried_at
  end

  test "a fresh calculation is served and the engine is not called" do
    WebMock.reset_executed_requests!
    combination = Combination.find_by!(SUMMER)
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    combination.calculations.create!(rate: 14_000, calculated_at: now - 3.minutes)
    current = combination.calculations.create!(rate: 15_000, calculated_at: now - 1.minute)

    travel_to(now) do
      get api_v1_pricing_url, params: SUMMER
      assert_equal now, combination.reload.last_queried_at
    end

    assert_response :ok
    assert_equal(
      {
        "rate" => "15000",
        "calculated_at" => current.reload.calculated_at.utc.iso8601,
        "expires_at" => current.expires_at.utc.iso8601
      },
      JSON.parse(response.body)
    )
    assert_not_requested :post, /pricing/
  end

  test "a miss stores the accepted rate and the next request reads it" do
    combination = Combination.find_by!(SUMMER)
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    combination.calculations.create!(rate: 14_000, calculated_at: now - 5.minutes)
    stub_request(:post, ENGINE).to_return(
      status: 200,
      body: { rates: [SUMMER.merge(rate: "15000")] }.to_json,
      headers: { "Content-Type" => "application/json" }
    )
    stored = {
      "rate" => "15000",
      "calculated_at" => now.iso8601,
      "expires_at" => (now + 5.minutes).iso8601
    }

    travel_to(now) do
      get api_v1_pricing_url, params: SUMMER
      assert_response :ok
      assert_equal stored, JSON.parse(response.body)
      assert_requested :post, ENGINE, times: 1,
        body: { attributes: [SUMMER] }.to_json,
        headers: { "Content-Type" => "application/json", "token" => "test-token" }

      get api_v1_pricing_url, params: SUMMER
      assert_response :ok
      assert_equal stored, JSON.parse(response.body)
      assert_requested :post, ENGINE, times: 1
    end

    assert_equal [14_000, 15_000], combination.calculations.order(:id).pluck(:rate)
  end

  test "a failed miss keeps the queried timestamp and can attach the expired rate" do
    combination = Combination.find_by!(SUMMER)
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    stub_request(:post, ENGINE).to_timeout

    travel_to(now) do
      get api_v1_pricing_url, params: SUMMER
      assert_equal now, combination.reload.last_queried_at
    end

    assert_response :gateway_timeout
    timeout = JSON.parse(response.body)
    assert_equal %w[code message request_id], timeout["error"].keys
    assert_equal(
      ["engine_timeout", "The pricing model did not respond in time."],
      timeout["error"].values_at("code", "message")
    )
    refute timeout.key?("last_expired_rate")
    assert_equal 0, combination.calculations.count
    assert_requested :post, ENGINE, times: 1

    expired = combination.calculations.create!(rate: 14_000, calculated_at: now - 10.minutes)
    WebMock.reset!
    stub_request(:post, ENGINE).to_return(status: 503, body: "down")
    travel_to(now) do
      get api_v1_pricing_url, params: SUMMER
    end

    assert_response :bad_gateway
    error = JSON.parse(response.body)
    assert_equal(
      ["engine_error", "The pricing model could not calculate a rate for this request."],
      error["error"].values_at("code", "message")
    )
    assert_equal(
      {
        "rate" => "14000",
        "calculated_at" => expired.reload.calculated_at.utc.iso8601,
        "expires_at" => expired.expires_at.utc.iso8601
      },
      error["last_expired_rate"]
    )
    assert_equal now, combination.reload.last_queried_at
    assert_requested :post, ENGINE, times: 1
  end
end
