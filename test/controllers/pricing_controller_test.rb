require "test_helper"

class Api::V1::PricingControllerTest < ActionDispatch::IntegrationTest
  SUMMER = { period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze

  test "a successful result is 200 with the calculation JSON" do
    snapshot = rate_snapshot(
      rate: 15_000,
      calculated_at: Time.utc(2026, 11, 29, 9, 0, 0),
      expires_at: Time.utc(2026, 11, 29, 9, 5, 0)
    )

    with_pricing_service(Result.success(snapshot)) do
      get api_v1_pricing_url, params: SUMMER
    end

    assert_response :ok
    assert_equal(
      {
        "rate" => "15000",
        "calculated_at" => "2026-11-29T09:00:00Z",
        "expires_at" => "2026-11-29T09:05:00Z"
      },
      JSON.parse(response.body)
    )
  end

  test "each failure code maps to its status and the error envelope" do
    Api::V1::PricingController::STATUS_BY_ERROR.each do |error, status|
      message = "fixture #{error.code}"
      result = error.failure(request_id: "req-#{error.code}", message:)

      with_pricing_service(result) do
        get api_v1_pricing_url, params: SUMMER
      end

      assert_response status
      body = JSON.parse(response.body)
      assert_equal %w[code message request_id], body["error"].keys
      assert_equal [error.code, message, "req-#{error.code}"], body["error"].values_at("code", "message", "request_id")
    end
  end

  test "expired-rate failures include last_expired_rate returned by the service" do
    store_ignored_calculation
    snapshot = rate_snapshot(
      rate: 14_000,
      calculated_at: Time.utc(2026, 11, 29, 8, 50, 0),
      expires_at: Time.utc(2026, 11, 29, 8, 55, 0)
    )

    Api::V1::PricingController::EXPIRED_RATE_ERRORS.each do |error|
      result = error.failure(request_id: "req", message: "fixture")
      with_pricing_service(result, last_expired_rate: snapshot) do |service|
        get api_v1_pricing_url, params: SUMMER
        assert service.expired_rate_asked?
      end

      body = JSON.parse(response.body)
      assert_equal(
        {
          "rate" => "14000",
          "calculated_at" => "2026-11-29T08:50:00Z",
          "expires_at" => "2026-11-29T08:55:00Z"
        },
        body["last_expired_rate"]
      )
      assert_equal [error.code, "fixture", "req"], body["error"].values_at("code", "message", "request_id")
    end
  end

  test "expired-rate failures omit last_expired_rate when the service returns nil" do
    store_ignored_calculation

    Api::V1::PricingController::EXPIRED_RATE_ERRORS.each do |error|
      result = error.failure(request_id: "req", message: "fixture")
      with_pricing_service(result, last_expired_rate: nil) do |service|
        get api_v1_pricing_url, params: SUMMER
        assert service.expired_rate_asked?
      end

      refute JSON.parse(response.body).key?("last_expired_rate"), error.code
    end
  end

  test "parameter errors omit last_expired_rate and do not ask the service" do
    store_ignored_calculation
    snapshot = rate_snapshot(
      rate: 14_000,
      calculated_at: Time.utc(2026, 11, 29, 8, 50, 0),
      expires_at: Time.utc(2026, 11, 29, 8, 55, 0)
    )

    [PricingService::Errors::MISSING_PARAMETER, CatalogClient::Errors::INVALID_PARAMETER].each do |error|
      result = error.failure(request_id: "req", message: "fixture")
      with_pricing_service(result, last_expired_rate: snapshot) do |service|
        get api_v1_pricing_url, params: SUMMER

        assert_response :bad_request
        refute JSON.parse(response.body).key?("last_expired_rate")
        refute service.expired_rate_asked?, "#{error.code} asked for last_expired_rate"
      end
    end
  end

  test "engine_unavailable Retry-After is the remaining cool-off with or without last_expired_rate" do
    message = EngineClient::Errors::UNAVAILABLE.message
    result = EngineClient::Errors::UNAVAILABLE.failure(request_id: "req")
    snapshot = rate_snapshot(
      rate: 14_000,
      calculated_at: Time.utc(2026, 11, 29, 8, 50, 0),
      expires_at: Time.utc(2026, 11, 29, 8, 55, 0)
    )
    remaining = 180

    [snapshot, nil].each do |expired|
      with_pricing_service(result, last_expired_rate: expired, circuit_breaker_retry_after: remaining) do
        get api_v1_pricing_url, params: SUMMER
      end

      assert_response :service_unavailable
      assert_equal remaining, Integer(response.get_header("Retry-After"))
      body = JSON.parse(response.body)
      assert_equal [message, EngineClient::Errors::UNAVAILABLE.code, "req"], body["error"].values_at("message", "code", "request_id")
      if expired
        assert_equal "14000", body.dig("last_expired_rate", "rate")
      else
        refute body.key?("last_expired_rate")
      end
    end
  end

  test "lock_timeout Retry-After is the sync timeout with or without last_expired_rate" do
    seconds = Pricing::Settings.current.sync_timeout_seconds
    message = PricingService::MissLock::TIMEOUT.message
    result = PricingService::MissLock::TIMEOUT.failure(request_id: "req")
    snapshot = rate_snapshot(
      rate: 14_000,
      calculated_at: Time.utc(2026, 11, 29, 8, 50, 0),
      expires_at: Time.utc(2026, 11, 29, 8, 55, 0)
    )

    [snapshot, nil].each do |expired|
      with_pricing_service(result, last_expired_rate: expired) do
        get api_v1_pricing_url, params: SUMMER
      end

      assert_response :gateway_timeout
      assert_equal seconds, Integer(response.get_header("Retry-After"))
      body = JSON.parse(response.body)
      assert_equal [message, PricingService::MissLock::TIMEOUT.code, "req"], body["error"].values_at("message", "code", "request_id")
      if expired
        assert_equal "14000", body.dig("last_expired_rate", "rate")
      else
        refute body.key?("last_expired_rate")
      end
    end
  end

  test "rate_pending Retry-After is the seconds until the next sweep" do
    interval = Pricing::Settings.current.refresh_interval_minutes * 60
    result = PricingService::Errors::RATE_PENDING.failure(request_id: "req", message: "fixture")
    boundary = sweep_boundary(Time.utc(2026, 11, 29, 9, 0, 0), interval)

    with_pricing_service(result) do
      travel_to(boundary) do
        get api_v1_pricing_url, params: SUMMER

        assert_response :service_unavailable
        assert_equal interval, Integer(response.get_header("Retry-After"))
      end

      later = boundary + 1.second
      travel_to(later) do
        get api_v1_pricing_url, params: SUMMER
        remaining = interval - (later.to_i % interval)

        assert_equal remaining, Integer(response.get_header("Retry-After"))
        assert_operator remaining, :>, 0
        assert_operator remaining, :<=, interval
      end
    end
  end

  private

  RateSnapshot = Data.define(:rate, :calculated_at, :expires_at)
  private_constant :RateSnapshot

  def rate_snapshot(rate: 15_000, calculated_at: Time.utc(2026, 11, 29, 9, 0, 0), expires_at: calculated_at + 5.minutes)
    RateSnapshot.new(rate:, calculated_at:, expires_at:)
  end

  # A stored row the action must not read. Inclusion comes only from the stub.
  def store_ignored_calculation
    Combination.find_by!(SUMMER).calculations.create!(
      rate: 1,
      calculated_at: Time.utc(2020, 1, 1, 0, 0, 0)
    )
  end

  def service_for(result, last_expired_rate: nil, circuit_breaker_retry_after: nil)
    flags = { asked: false }
    service = Object.new
    service.define_singleton_method(:call) { result }
    service.define_singleton_method(:circuit_breaker_retry_after) { circuit_breaker_retry_after }
    service.define_singleton_method(:last_expired_rate) do
      flags[:asked] = true
      last_expired_rate
    end
    service.define_singleton_method(:expired_rate_asked?) { flags[:asked] }
    service
  end

  # Minitest treats a stub value that responds to call as the constructor.
  # The fake service does, so return it from a lambda instead.
  def with_pricing_service(result, last_expired_rate: nil, circuit_breaker_retry_after: nil)
    service = service_for(result, last_expired_rate:, circuit_breaker_retry_after:)
    PricingService.stub(:new, ->(*_args, **_kwargs) { service }) { yield service }
  end

  def sweep_boundary(time, interval)
    remainder = time.to_i % interval
    remainder.zero? ? time : time + (interval - remainder)
  end
end
