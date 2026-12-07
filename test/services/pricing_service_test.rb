require "test_helper"

class PricingServiceTest < ActiveSupport::TestCase
  SUMMER = { period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze
  AUTUMN = { period: "Autumn", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze
  WINTER = { period: "Winter", hotel: "GitawayHotel", room: "BooleanTwin" }.freeze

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
          ["missing_parameter", "Missing required parameters: period, hotel, and room.", "req"],
          [result.code, result.message, result.request_id]
        )
        assert_nil combination.reload.last_queried_at
      end
    end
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
        "invalid_parameter",
        "Invalid period. Must be one of: Summer, Autumn, Winter, Spring. Invalid hotel. Invalid room.",
        "req"
      ],
      [result.code, result.message, result.request_id]
    )
    assert_nil combination.reload.last_queried_at
  end

  test "a current calculation is served without calling the engine and stamps last_queried_at" do
    combination = Combination.find_by!(SUMMER)
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    current = combination.calculations.create!(rate: 15_000, calculated_at: now - 1.minute)
    limiter = Object.new
    limiter.define_singleton_method(:rate_limited?) { true }
    limiter.define_singleton_method(:record_send) { raise "engine send was recorded" }

    result = travel_to(now) do
      PricingService.new(**SUMMER, request_id: "req", engine: engine_raising, rate_limiter: limiter).call
    end

    assert result.success?
    assert_equal current, result.value
    assert_equal now, combination.reload.last_queried_at
  end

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

    now = Time.utc(2026, 11, 29, 9, 0, 0)
    result = travel_to(now) do
      PricingService.new(**SUMMER, request_id: "req", engine:, rate_limiter: limiter).call
    end

    assert result.success?
    assert_equal [[SUMMER, Pricing::Settings.current.sync_timeout_seconds, "req"]], calls
    assert_equal 15_000, result.value.rate
    assert_instance_of Integer, result.value.rate
    assert_equal [:check, :check, :record], events
    assert_equal [15_000], Combination.find_by!(SUMMER).calculations.order(:id).pluck(:rate)

    again = travel_to(now + 1.second) do
      PricingService.new(**SUMMER, request_id: "again", engine:, rate_limiter: limiter).call
    end

    assert again.success?
    assert_equal result.value, again.value
    assert_equal [[SUMMER, Pricing::Settings.current.sync_timeout_seconds, "req"]], calls
    assert_equal [:check, :check, :record], events
  end

  test "an engine timeout is returned, stamps last_queried_at, and stores nothing" do
    combination = Combination.find_by!(SUMMER)
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    failure = Result.failure(code: "engine_timeout", message: "timed out", request_id: "req")

    result = travel_to(now) do
      PricingService.new(
        **SUMMER,
        request_id: "req",
        engine: engine_returning(failure),
        rate_limiter: allowing_limiter
      ).call
    end

    assert_equal ["engine_timeout", "timed out", "req"], [result.code, result.message, result.request_id]
    assert_equal now, combination.reload.last_queried_at
    assert_equal 0, combination.calculations.count
  end

  test "an engine error is returned and stamps last_queried_at" do
    combination = Combination.find_by!(SUMMER)
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    failure = Result.failure(code: "engine_error", message: "engine down", request_id: "req")

    result = travel_to(now) do
      PricingService.new(
        **SUMMER,
        request_id: "req",
        engine: engine_returning(failure),
        rate_limiter: allowing_limiter
      ).call
    end

    assert_equal ["engine_error", "engine down", "req"], [result.code, result.message, result.request_id]
    assert_equal now, combination.reload.last_queried_at
  end

  test "the winner does not send when the cap is spent under the lock" do
    events = []
    limiter = Object.new
    limiter.define_singleton_method(:rate_limited?) do
      events << :check
      events.count(:check) >= 2
    end
    limiter.define_singleton_method(:record_send) { events << :record }
    now = Time.utc(2026, 11, 29, 9, 0, 0)

    result = travel_to(now) do
      PricingService.new(
        **SUMMER,
        request_id: "winner",
        engine: engine_raising,
        rate_limiter: limiter
      ).call
    end

    assert_equal ["rate_pending", PricingService::RATE_PENDING, "winner"],
      [result.code, result.message, result.request_id]
    assert_equal [:check, :check], events
    assert_equal now, Combination.find_by!(SUMMER).reload.last_queried_at
  end

  # The second send lands near the end of the first send's 24h window. One second
  # later that first send has aged out, so a sliding window would allow another
  # POST. The block does not, until its own 24h ends.
  test "a blocked miss stays blocked for 24 hours and does not trickle back" do
    calls = []
    engine = Object.new
    engine.define_singleton_method(:fetch) do |combinations, **|
      calls << combinations
      Result.failure(code: "engine_timeout", message: "timed out", request_id: "send")
    end

    with_rate_limit(CalculationMissRateLimiter, 2) do
      start = Time.utc(2026, 11, 29, 9, 0, 0)

      travel_to(start) do
        result = PricingService.new(**SUMMER, request_id: "1", engine:).call
        assert_equal "engine_timeout", result.code
      end

      near_end = start + 86_390.seconds
      travel_to(near_end) do
        second = PricingService.new(**SUMMER, request_id: "2", engine:).call
        assert_equal "engine_timeout", second.code

        blocked = PricingService.new(**AUTUMN, request_id: "3", engine:).call
        assert_equal "rate_pending", blocked.code
      end
      assert_equal [SUMMER, SUMMER], calls

      travel_to(start + 86_401.seconds) do
        blocked = PricingService.new(**WINTER, request_id: "4", engine:).call
        assert_equal "rate_pending", blocked.code
      end
      assert_equal [SUMMER, SUMMER], calls

      travel_to(near_end + 24.hours + 1.second) do
        resumed = PricingService.new(**WINTER, request_id: "5", engine:).call
        assert_equal "engine_timeout", resumed.code
      end
      assert_equal [SUMMER, SUMMER, WINTER], calls
    end
  end

  test "five consecutive failed sends open the breaker and the next miss does not send" do
    calls = []
    events = []
    engine = failing_engine(["engine_timeout"], calls)
    limiter = counting_limiter(events)
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    combination = Combination.find_by!(AUTUMN)

    travel_to(now) do
      Pricing::Settings.current.breaker_threshold.times do |i|
        failed = PricingService.new(**SUMMER, request_id: "fail-#{i}", engine:, rate_limiter: limiter).call
        assert_equal "engine_timeout", failed.code
      end

      result = PricingService.new(**AUTUMN, request_id: "next", engine:, rate_limiter: limiter).call

      assert_equal ["engine_unavailable", PricingService::ENGINE_UNAVAILABLE, "next"],
        [result.code, result.message, result.request_id]
      assert_equal now, combination.reload.last_queried_at
    end

    assert_equal Array.new(Pricing::Settings.current.breaker_threshold, SUMMER), calls
    assert_equal [:check, :check, :record] * Pricing::Settings.current.breaker_threshold, events
  end

  test "an open breaker reports the remaining cool-off and the same last_expired_rate rule" do
    calls = []
    engine = failing_engine(["engine_timeout"], calls)
    limiter = allowing_limiter
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    cool_off = Pricing::Settings.current.breaker_cool_off_minutes * 60
    summer = Combination.find_by!(SUMMER)
    expired = summer.calculations.create!(rate: 14_000, calculated_at: now - 10.minutes)
    autumn = Combination.find_by!(AUTUMN)

    travel_to(now) do
      open_breaker(engine:, limiter:)

      with_expired = PricingService.new(**SUMMER, request_id: "with", engine: engine_raising, rate_limiter: limiter)
      without = PricingService.new(**AUTUMN, request_id: "without", engine: engine_raising, rate_limiter: limiter)
      with_result = with_expired.call
      without_result = without.call

      assert_equal "engine_unavailable", with_result.code
      assert_equal "engine_unavailable", without_result.code
      assert_equal expired, with_expired.last_expired_rate
      assert_nil without.last_expired_rate
      assert_equal cool_off, with_expired.circuit_breaker_retry_after
      assert_equal cool_off, without.circuit_breaker_retry_after
      assert_equal now, summer.reload.last_queried_at
      assert_equal now, autumn.reload.last_queried_at
    end

    travel_to(now + 1.second) do
      later = PricingService.new(**SUMMER, request_id: "later", engine: engine_raising, rate_limiter: limiter)
      later.call

      assert_equal cool_off - 1, later.circuit_breaker_retry_after
    end
    assert_equal Array.new(Pricing::Settings.current.breaker_threshold, SUMMER), calls
  end

  test "a fresh calculation is served while the breaker is open" do
    calls = []
    engine = failing_engine(["engine_timeout"], calls)
    limiter = counting_limiter([])
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    combination = Combination.find_by!(SUMMER)

    current = travel_to(now) do
      open_breaker(engine:, limiter:)
      combination.calculations.create!(rate: 15_000, calculated_at: now)

      result = PricingService.new(**SUMMER, request_id: "fresh", engine: engine_raising, rate_limiter: limiter).call
      assert result.success?
      result.value
    end

    assert_equal 15_000, current.rate
    assert_equal Array.new(Pricing::Settings.current.breaker_threshold, SUMMER), calls
    assert_equal now, combination.reload.last_queried_at
  end

  test "a successful send resets the failure count and a miss sends again after cool-off" do
    calls = []
    outcomes = []
    engine = Object.new
    engine.define_singleton_method(:fetch) do |combinations, **|
      calls << combinations
      outcome = outcomes.shift
      if outcome == :success
        Result.success("15000")
      else
        Result.failure(code: "engine_timeout", message: "timed out", request_id: "send")
      end
    end
    limiter = allowing_limiter
    start = Time.utc(2026, 11, 29, 9, 0, 0)
    threshold = Pricing::Settings.current.breaker_threshold
    cool_off = Pricing::Settings.current.breaker_cool_off_minutes.minutes
    outcomes.concat([:timeout] * (threshold - 1))
    outcomes << :success
    outcomes.concat([:timeout] * threshold)
    outcomes << :timeout

    travel_to(start) do
      (threshold - 1).times do |i|
        failed = PricingService.new(**SUMMER, request_id: "before-#{i}", engine:, rate_limiter: limiter).call
        assert_equal "engine_timeout", failed.code
      end

      stored = PricingService.new(**SUMMER, request_id: "reset", engine:, rate_limiter: limiter).call
      assert stored.success?
    end

    opened_at = start + cool_off + 1.minute
    travel_to(opened_at) do
      (threshold - 1).times do |i|
        failed = PricingService.new(**AUTUMN, request_id: "after-#{i}", engine:, rate_limiter: limiter).call
        assert_equal "engine_timeout", failed.code
      end

      opening = PricingService.new(**AUTUMN, request_id: "opening", engine:, rate_limiter: limiter).call
      assert_equal "engine_timeout", opening.code

      blocked = PricingService.new(**WINTER, request_id: "blocked", engine:, rate_limiter: limiter).call
      assert_equal "engine_unavailable", blocked.code
    end

    travel_to(opened_at + cool_off) do
      still = PricingService.new(**WINTER, request_id: "still", engine:, rate_limiter: limiter).call
      assert_equal "engine_unavailable", still.code
    end

    travel_to(opened_at + cool_off + 1.second) do
      resumed = PricingService.new(**WINTER, request_id: "resumed", engine:, rate_limiter: limiter).call
      assert_equal "engine_timeout", resumed.code
    end

    assert_equal(
      Array.new(threshold, SUMMER) + Array.new(threshold, AUTUMN) + [WINTER],
      calls
    )
    assert_empty outcomes
  end

  test "timeouts and engine errors count toward the same breaker" do
    calls = []
    codes = %w[engine_timeout engine_error]
    engine = failing_engine(codes, calls)
    limiter = allowing_limiter
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    threshold = Pricing::Settings.current.breaker_threshold

    travel_to(now) do
      threshold.times do |i|
        failed = PricingService.new(**SUMMER, request_id: "mix-#{i}", engine:, rate_limiter: limiter).call
        assert_equal codes[i % codes.size], failed.code
      end

      blocked = PricingService.new(**SUMMER, request_id: "next", engine:, rate_limiter: limiter).call
      assert_equal "engine_unavailable", blocked.code
    end

    assert_equal Array.new(threshold, SUMMER), calls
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
    engine.define_singleton_method(:fetch) do |*, **|
      raise "engine was called"
    end
    engine
  end

  def engine_returning(result)
    engine = Object.new
    engine.define_singleton_method(:fetch) { |*, **| result }
    engine
  end

  def allowing_limiter
    limiter = Object.new
    limiter.define_singleton_method(:rate_limited?) { false }
    limiter.define_singleton_method(:record_send) { nil }
    limiter
  end

  def counting_limiter(events)
    limiter = Object.new
    limiter.define_singleton_method(:rate_limited?) do
      events << :check
      false
    end
    limiter.define_singleton_method(:record_send) { events << :record }
    limiter
  end

  def failing_engine(codes, calls)
    engine = Object.new
    engine.define_singleton_method(:fetch) do |combinations, **|
      calls << combinations
      code = codes[(calls.size - 1) % codes.size]
      Result.failure(code:, message: code, request_id: "send")
    end
    engine
  end

  def open_breaker(engine:, limiter:)
    Pricing::Settings.current.breaker_threshold.times do |i|
      failed = PricingService.new(**SUMMER, request_id: "open-#{i}", engine:, rate_limiter: limiter).call
      assert_equal "engine_timeout", failed.code
    end
  end
end
