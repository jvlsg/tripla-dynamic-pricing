require "test_helper"

class PricingServiceTest < ActiveSupport::TestCase
  SUMMER = { period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze
  AUTUMN = { period: "Autumn", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze

  test "a blank period, hotel, or room is missing_parameter" do
    combination = Combination.find_by!(SUMMER)

    [nil, "", " "].each do |blank|
      %i[period hotel room].each do |field|
        result = PricingService.new(
          **SUMMER.merge(field => blank),
          request_id: "req",
          engine: engine_raising
        ).call

        assert_equal(
          [PricingService::Errors::MISSING_PARAMETER.code, PricingService::Errors::MISSING_PARAMETER.message, "req"],
          [result.code, result.message, result.request_id]
        )
        assert_equal PricingService::Errors::MISSING_PARAMETER, result.error
        assert_nil combination.reload.last_queried_at
      end
    end
    assert_no_engine_post
  end

  test "an invalid catalog triple returns the catalog failure" do
    combination = Combination.find_by!(SUMMER)

    result = PricingService.new(
      period: "Nope",
      hotel: "Nope",
      room: "Nope",
      request_id: "req",
      engine: engine_raising
    ).call

    assert_equal(
      [
        CatalogClient::Errors::INVALID_PARAMETER.code,
        [
          CatalogClient::Errors.invalid_period(%w[Summer Autumn Winter Spring]),
          CatalogClient::Errors::INVALID_HOTEL,
          CatalogClient::Errors::INVALID_ROOM
        ].join(" "),
        "req"
      ],
      [result.code, result.message, result.request_id]
    )
    assert_nil combination.reload.last_queried_at
    assert_no_engine_post
  end

  test "a current calculation is served without calling the engine and stamps last_queried_at" do
    combination = Combination.find_by!(SUMMER)
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    current = combination.calculations.create!(rate: 15_000, calculated_at: now - 1.minute)

    result = travel_to(now) do
      PricingService.new(**SUMMER, request_id: "req", engine: engine_raising).call
    end

    assert result.success?
    assert_equal current, result.value
    assert_equal now, combination.reload.last_queried_at
    assert_no_engine_post
  end

  test "a fresh calculation is served while the breaker is open, before the lock" do
    combination = Combination.find_by!(SUMMER)
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    calls = []

    travel_to(now) do
      force_open_engine_breaker
      current = combination.calculations.create!(rate: 15_000, calculated_at: now)
      result = PricingService.new(**SUMMER, request_id: "fresh", engine: engine_recording(calls)).call

      assert result.success?
      assert_equal current, result.value
      assert EngineClient::Breaker.current.open?
    end

    assert_empty calls
    assert_equal now, combination.reload.last_queried_at
    refute Rails.application.config.x.redis.exists?(PricingService::MissLock.lock_key_for(combination))
    assert_no_engine_post
  end

  test "a miss asks the client with the sync timeout and stores the calculation" do
    calls = []
    engine = engine_recording(calls, rates_for(SUMMER, 15_000))
    now = Time.utc(2026, 11, 29, 9, 0, 0)

    result = travel_to(now) do
      PricingService.new(**SUMMER, request_id: "req", engine: engine).call
    end

    assert result.success?
    assert_equal [[SUMMER, Pricing::Settings.current.sync_timeout_seconds, "req"]], calls
    assert_equal 15_000, result.value.rate
    assert_instance_of Integer, result.value.rate
    assert_equal [15_000], Combination.find_by!(SUMMER).calculations.order(:id).pluck(:rate)

    again = travel_to(now + 1.second) do
      PricingService.new(**SUMMER, request_id: "again", engine: engine).call
    end

    assert again.success?
    assert_equal result.value, again.value
    assert_equal [[SUMMER, Pricing::Settings.current.sync_timeout_seconds, "req"]], calls
    assert_no_engine_post
  end

  test "a list that does not contain the combination is engine_error and stores nothing" do
    combination = Combination.find_by!(SUMMER)
    now = Time.utc(2026, 11, 29, 9, 0, 0)

    result = travel_to(now) do
      PricingService.new(
        **SUMMER,
        request_id: "req",
        engine: engine_recording([], rates_for(AUTUMN, 15_000))
      ).call
    end

    assert_equal(
      [EngineClient::Errors::INTERNAL_ERROR.code, EngineClient::Errors::INTERNAL_ERROR.message, "req"],
      [result.code, result.message, result.request_id]
    )
    assert_equal now, combination.reload.last_queried_at
    assert_equal 0, combination.calculations.count
    assert_no_engine_post
  end

  test "an engine timeout is returned, stamps last_queried_at, and stores nothing" do
    combination = Combination.find_by!(SUMMER)
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    failure = EngineClient::Errors::TIMEOUT.failure(request_id: "req", message: "timed out")

    result = travel_to(now) do
      PricingService.new(**SUMMER, request_id: "req", engine: engine_returning(failure)).call
    end

    assert_equal [EngineClient::Errors::TIMEOUT.code, "timed out", "req"], [result.code, result.message, result.request_id]
    assert_equal now, combination.reload.last_queried_at
    assert_equal 0, combination.calculations.count
    assert_no_engine_post
  end

  test "an engine error is returned and stamps last_queried_at" do
    combination = Combination.find_by!(SUMMER)
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    failure = EngineClient::Errors::INTERNAL_ERROR.failure(request_id: "req", message: "engine down")

    result = travel_to(now) do
      PricingService.new(**SUMMER, request_id: "req", engine: engine_returning(failure)).call
    end

    assert_equal [EngineClient::Errors::INTERNAL_ERROR.code, "engine down", "req"], [result.code, result.message, result.request_id]
    assert_equal now, combination.reload.last_queried_at
    assert_equal 0, combination.calculations.count
  end

  test "a spent miss budget from the client is rate_pending and stores nothing" do
    combination = Combination.find_by!(SUMMER)
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    failure = EngineClient::Errors::BUDGET_SPENT.failure(request_id: "winner", message: "spent")

    result = travel_to(now) do
      PricingService.new(**SUMMER, request_id: "winner", engine: engine_returning(failure)).call
    end

    assert_equal [PricingService::Errors::RATE_PENDING.code, PricingService::Errors::RATE_PENDING.message, "winner"],
      [result.code, result.message, result.request_id]
    assert_equal PricingService::Errors::RATE_PENDING, result.error
    assert_equal now, combination.reload.last_queried_at
    assert_equal 0, combination.calculations.count
    assert_no_engine_post
  end

  test "an unavailable client result is returned and stores nothing" do
    combination = Combination.find_by!(SUMMER)
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    failure = EngineClient::Errors::UNAVAILABLE.failure(request_id: "req")

    result = travel_to(now) do
      PricingService.new(**SUMMER, request_id: "req", engine: engine_returning(failure)).call
    end

    assert_equal [EngineClient::Errors::UNAVAILABLE.code, EngineClient::Errors::UNAVAILABLE.message, "req"],
      [result.code, result.message, result.request_id]
    assert_equal now, combination.reload.last_queried_at
    assert_equal 0, combination.calculations.count
    assert_no_engine_post
  end

  test "last_expired_rate is nil when no stored row is expired" do
    combination = Combination.find_by!(SUMMER)
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    service = PricingService.new(**SUMMER, request_id: "req", engine: engine_raising)

    travel_to(now) do
      assert_nil service.last_expired_rate
    end

    combination.calculations.create!(rate: 14_000, calculated_at: now - 3.minutes)
    combination.calculations.create!(rate: 15_000, calculated_at: now - 1.minute)

    travel_to(now) do
      assert_nil service.last_expired_rate
    end
  end

  test "last_expired_rate is the newest expired row and breaks ties by id" do
    combination = Combination.find_by!(SUMMER)
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    combination.calculations.create!(rate: 11_000, calculated_at: now - 20.minutes)
    same = now - 10.minutes
    earlier_id = combination.calculations.create!(rate: 12_000, calculated_at: same)
    newest = combination.calculations.create!(rate: 13_000, calculated_at: same)
    newest.update_column(:expires_at, now)
    combination.calculations.create!(rate: 15_000, calculated_at: now - 1.minute)
    other = Combination.find_by!(AUTUMN).calculations.create!(rate: 99_000, calculated_at: now - 30.seconds)
    other.update_column(:expires_at, now - 1.second)

    found = travel_to(now) do
      PricingService.new(**SUMMER, request_id: "req", engine: engine_raising).last_expired_rate
    end

    assert newest.id > earlier_id.id
    assert_instance_of Calculation, found
    assert_equal newest, found
  end

  private

  def engine_raising
    engine = Object.new
    engine.define_singleton_method(:list_rates) do |*, **|
      raise "engine was called"
    end
    engine
  end

  def engine_returning(result)
    engine = Object.new
    engine.define_singleton_method(:list_rates) { |*, **| result }
    engine
  end

  def engine_recording(calls, result = nil)
    engine = Object.new
    engine.define_singleton_method(:list_rates) do |combinations, timeout_seconds:, request_id:|
      calls << [combinations, timeout_seconds, request_id]
      result
    end
    engine
  end

  def rates_for(triple, amount)
    Result.success([
      EngineClient::Rate.new(period: triple[:period], hotel: triple[:hotel], room: triple[:room], rate: amount)
    ])
  end

  def assert_no_engine_post
    assert_not_requested :post, %r{/pricing}
  end
end
