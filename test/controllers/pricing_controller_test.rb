require "test_helper"

class Api::V1::PricingControllerTest < ActionDispatch::IntegrationTest
  SUMMER = { period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze
  AUTUMN = { period: "Autumn", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze
  WINTER = { period: "Winter", hotel: "GitawayHotel", room: "BooleanTwin" }.freeze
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

  test "a spent miss cap returns rate_pending and still serves a fresh calculation" do
    with_rate_limit(CalculationMissRateLimiter, 2) do
      now = Time.utc(2026, 11, 29, 9, 0, 0)
      stub_request(:post, ENGINE).to_timeout

      travel_to(now) do
        get api_v1_pricing_url, params: SUMMER.merge(hotel: " ")
        assert_response :bad_request
        assert_not_requested :post, /pricing/

        get api_v1_pricing_url, params: SUMMER
        assert_response :gateway_timeout
        assert_requested :post, ENGINE, times: 1

        WebMock.reset!
        stub_request(:post, ENGINE).to_return(status: 503, body: "down")
        get api_v1_pricing_url, params: SUMMER
        assert_response :bad_gateway
        assert_requested :post, ENGINE, times: 1
      end

      WebMock.reset!
      autumn = Combination.find_by!(AUTUMN)
      expired = autumn.calculations.create!(rate: 14_000, calculated_at: now - 10.minutes)
      interval = Pricing::Settings.current.refresh_interval_seconds

      travel_to(now) do
        get api_v1_pricing_url, params: AUTUMN
        assert_response :service_unavailable
        with_rate = JSON.parse(response.body)
        retry_after = response.get_header("Retry-After").to_i

        get api_v1_pricing_url, params: WINTER
        assert_response :service_unavailable
        without_rate = JSON.parse(response.body)

        assert_equal(
          ["rate_pending", "No current rate for this room yet. It is queued for the next refresh."],
          with_rate["error"].values_at("code", "message")
        )
        assert_equal with_rate["error"].values_at("code", "message"), without_rate["error"].values_at("code", "message")
        refute_equal with_rate["error"]["request_id"], without_rate["error"]["request_id"]
        assert_equal retry_after, response.get_header("Retry-After").to_i
        assert_operator retry_after, :>, 0
        assert_operator retry_after, :<=, interval
        assert_equal(
          {
            "rate" => "14000",
            "calculated_at" => expired.reload.calculated_at.utc.iso8601,
            "expires_at" => expired.expires_at.utc.iso8601
          },
          with_rate["last_expired_rate"]
        )
        refute without_rate.key?("last_expired_rate")
        assert_equal [now, now], [autumn.reload.last_queried_at, Combination.find_by!(WINTER).last_queried_at]

        current = Combination.find_by!(SUMMER).calculations.create!(rate: 15_000, calculated_at: now - 1.minute)
        get api_v1_pricing_url, params: SUMMER
        assert_response :ok
        assert_equal current.rate.to_s, JSON.parse(response.body).fetch("rate")
        assert_not_requested :post, /pricing/
      end
    end
  end

  # The second send lands near the end of the first send's 24h window. One second
  # later that first send has aged out, so a sliding window would allow another
  # POST. The block does not, until its own 24h ends.
  test "a blocked miss stays blocked for 24 hours and does not trickle back" do
    with_rate_limit(CalculationMissRateLimiter, 2) do
      start = Time.utc(2026, 11, 29, 9, 0, 0)
      stub_request(:post, ENGINE).to_timeout

      travel_to(start) do
        get api_v1_pricing_url, params: SUMMER
        assert_response :gateway_timeout
      end

      near_end = start + 86_390.seconds
      travel_to(near_end) do
        get api_v1_pricing_url, params: SUMMER
        assert_response :gateway_timeout
        get api_v1_pricing_url, params: AUTUMN
        assert_response :service_unavailable
      end
      assert_requested :post, ENGINE, times: 2

      travel_to(start + 86_401.seconds) do
        get api_v1_pricing_url, params: WINTER
        assert_response :service_unavailable
      end
      assert_requested :post, ENGINE, times: 2

      travel_to(near_end + 24.hours + 1.second) do
        get api_v1_pricing_url, params: WINTER
        assert_response :gateway_timeout
      end
      assert_requested :post, ENGINE, times: 3
    end
  end
end
