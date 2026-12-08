require "test_helper"

class SweepCombinationsTest < ActiveSupport::TestCase
  SUMMER = { period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze
  AUTUMN = { period: "Autumn", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze
  WINTER = { period: "Winter", hotel: "GitawayHotel", room: "BooleanTwin" }.freeze

  setup do
    Calculation.delete_all
    Combination.update_all(last_queried_at: nil)
    @now = Time.utc(2026, 11, 29, 9, 0, 0)
    @summer = Combination.find_by!(SUMMER)
    @autumn = Combination.find_by!(AUTUMN)
    @winter = Combination.find_by!(WINTER)
  end

  test "a Combination inside the relevancy window is sent and never-queried or stale ones are not" do
    calls = []
    engine = recording_engine(calls, "15000")

    travel_to(@now) do
      @summer.update!(last_queried_at: @now - 5.minutes)
      @autumn.update!(last_queried_at: nil)
      @winter.update!(last_queried_at: @now - 31.minutes)

      SweepCombinations.call(engine:, breaker: allowing_breaker, rate_limiter: allowing_limiter)
    end

    assert_equal [[@summer]], calls
    assert_equal [15_000], @summer.calculations.order(:id).pluck(:rate)
    assert_equal 0, @autumn.calculations.count
    assert_equal 0, @winter.calculations.count
  end

  test "an empty relevant set sends nothing" do
    calls = []
    engine = recording_engine(calls, "15000")
    Combination.update_all(last_queried_at: nil)

    travel_to(@now) do
      SweepCombinations.call(engine:, breaker: allowing_breaker, rate_limiter: allowing_limiter)
    end

    assert_empty calls
  end

  test "a relevant set larger than the batch size is split into POSTs of that size with the cron timeout" do
    calls = []
    timeouts = []
    request_ids = []
    engine = Object.new
    engine.define_singleton_method(:fetch) do |combinations, timeout_seconds:, request_id:|
      calls << combinations
      timeouts << timeout_seconds
      request_ids << request_id
      rates = Array(combinations).map do |combination|
        EngineClient::Rate.new(
          period: combination.period,
          hotel: combination.hotel,
          room: combination.room,
          rate: "15000"
        )
      end
      Result.success(rates)
    end

    travel_to(@now) do
      Combination.find_each { |c| c.update!(last_queried_at: @now) }

      SweepCombinations.call(
        engine:,
        breaker: allowing_breaker,
        rate_limiter: allowing_limiter,
        settings: settings_with(batch_size: 2)
      )
    end

    assert_operator calls.size, :>, 1
    assert calls.all? { |batch| batch.size <= 2 }
    assert_equal Combination.count, calls.sum(&:size)
    assert_equal [Pricing::Settings.current.cron_timeout_seconds], timeouts.uniq
    assert_equal [nil], request_ids.uniq
  end

  test "each successful price is stored even when the rate string matches the previous row" do
    calls = []
    engine = recording_engine(calls, "15000")

    travel_to(@now) do
      @summer.update!(last_queried_at: @now)
      existing = @summer.calculations.create!(rate: 15_000, calculated_at: @now - 1.minute)

      SweepCombinations.call(engine:, breaker: allowing_breaker, rate_limiter: allowing_limiter)

      assert_equal 2, @summer.calculations.count
      newest = @summer.current_calculation(@now)
      assert_equal 15_000, newest.rate
      refute_equal existing.id, newest.id
    end
  end

  test "after a successful sweep pricing returns the stored Calculation without calling the Engine" do
    engine = recording_engine([], "16000")

    travel_to(@now) do
      @summer.update!(last_queried_at: @now)
      SweepCombinations.call(engine:, breaker: allowing_breaker, rate_limiter: allowing_limiter)

      result = PricingService.new(**SUMMER, request_id: "req", engine: engine_raising).call

      assert result.success?
      assert_equal 16_000, result.value.rate
    end
  end

  test "a failed batch is retried once and the retry counts against the cron cap and breaker" do
    calls = []
    events = []
    outcomes = [
      Result.failure(code: "engine_timeout", message: "timed out", request_id: nil),
      Result.success("17000")
    ]
    engine = Object.new
    engine.define_singleton_method(:fetch) do |combinations, **|
      calls << combinations
      outcomes.shift
    end
    limiter = counting_limiter(events)

    travel_to(@now) do
      @summer.update!(last_queried_at: @now)
      SweepCombinations.call(engine:, breaker: EngineBreaker.current, rate_limiter: limiter)
    end

    assert_equal [@summer], calls.first
    assert_equal 2, calls.size
    # Cap check before the batch, then again before each attempt.
    assert_equal [:check, :check, :record, :check, :record], events
    assert_equal [17_000], @summer.calculations.order(:id).pluck(:rate)
  end


  test "RETRIES_PER_BATCH 0 sends a failed batch only once" do
    calls = []
    engine = Object.new
    engine.define_singleton_method(:fetch) do |combinations, **|
      calls << combinations
      Result.failure(code: "engine_timeout", message: "timed out", request_id: nil)
    end

    travel_to(@now) do
      @summer.update!(last_queried_at: @now)
      SweepCombinations.call(
        engine:,
        breaker: allowing_breaker,
        rate_limiter: allowing_limiter,
        settings: settings_with(retries_per_batch: 0)
      )
    end

    assert_equal 1, calls.size
    assert_equal 0, @summer.calculations.count
  end


  test "a successful batch stays stored when a later batch fails after retry" do
    calls = []
    engine = Object.new
    engine.define_singleton_method(:fetch) do |combinations, **|
      calls << combinations.map { |c| [c.period, c.hotel, c.room] }
      first = combinations.first
      if first.period == "Summer"
        Result.success("15000")
      else
        Result.failure(code: "engine_error", message: "down", request_id: nil)
      end
    end

    travel_to(@now) do
      @summer.update!(last_queried_at: @now)
      @autumn.update!(last_queried_at: @now)

      SweepCombinations.call(
        engine:,
        breaker: allowing_breaker,
        rate_limiter: allowing_limiter,
        settings: settings_with(batch_size: 1)
      )
    end

    assert_equal [15_000], @summer.calculations.order(:id).pluck(:rate)
    assert_equal 0, @autumn.calculations.count
    # summer success once, autumn fail + retry
    assert_equal 3, calls.size
  end

  test "a failed tick leaves a still-fresh Calculation available to readers" do
    engine = Object.new
    engine.define_singleton_method(:fetch) do |*|
      Result.failure(code: "engine_timeout", message: "timed out", request_id: nil)
    end

    travel_to(@now) do
      fresh = @summer.calculations.create!(rate: 14_000, calculated_at: @now - 1.minute)
      @summer.update!(last_queried_at: @now)

      SweepCombinations.call(engine:, breaker: allowing_breaker, rate_limiter: allowing_limiter)

      assert_equal fresh, @summer.current_calculation(@now)
    end
  end

  test "when the cron Pause action is blocked the tick sends no further POST" do
    calls = []
    engine = recording_engine(calls, "15000")

    travel_to(@now) do
      Combination.find_each { |c| c.update!(last_queried_at: @now) }

      with_rate_limit(CalculationCronRateLimiter, 1) do
        SweepCombinations.call(
          engine:,
          breaker: allowing_breaker,
          rate_limiter: CalculationCronRateLimiter.current,
          settings: settings_with(batch_size: 1)
        )
      end
    end

    assert_equal 1, calls.size
  end

  test "a blocked cron Pause lasts 24h without trickle-back while miss sends use the miss action" do
    cron_calls = []
    miss_calls = []
    cron_engine = recording_engine(cron_calls, "15000")
    miss_engine = recording_engine(miss_calls, "15000")

    with_rate_limit(CalculationCronRateLimiter, 1) do
      start = @now
      travel_to(start) do
        @summer.update!(last_queried_at: start)
        SweepCombinations.call(
          engine: cron_engine,
          breaker: allowing_breaker,
          rate_limiter: CalculationCronRateLimiter.current
        )
      end
      assert_equal 1, cron_calls.size

      # Pause applies the block on the next rate_limited? check after the cap is hit.
      blocked_at = start + 1.second
      travel_to(blocked_at) do
        assert CalculationCronRateLimiter.current.rate_limited?
        @autumn.update!(last_queried_at: Time.current)
        SweepCombinations.call(
          engine: cron_engine,
          breaker: allowing_breaker,
          rate_limiter: CalculationCronRateLimiter.current
        )
        PricingService.new(**WINTER, request_id: "miss", engine: miss_engine).call
      end
      assert_equal 1, cron_calls.size
      assert_equal 1, miss_calls.size

      travel_to(blocked_at + 86_399.seconds) do
        assert CalculationCronRateLimiter.current.rate_limited?
      end

      travel_to(blocked_at + 24.hours + 1.second) do
        refute CalculationCronRateLimiter.current.rate_limited?
        @winter.update!(last_queried_at: Time.current)
        SweepCombinations.call(
          engine: cron_engine,
          breaker: allowing_breaker,
          rate_limiter: CalculationCronRateLimiter.current
        )
      end
      assert_equal 2, cron_calls.size
    end
  end

  test "an open breaker sends nothing and does not increment the cron Pause action" do
    calls = []
    events = []
    engine = recording_engine(calls, "15000")
    limiter = counting_limiter(events)

    travel_to(@now) do
      open_shared_breaker
      @summer.update!(last_queried_at: @now)

      SweepCombinations.call(engine:, breaker: EngineBreaker.current, rate_limiter: limiter)
    end

    assert_empty calls
    assert_empty events
  end

  test "failed cron sends open the shared breaker used by the miss path" do
    calls = []
    engine = Object.new
    engine.define_singleton_method(:fetch) do |combinations, **|
      calls << combinations
      Result.failure(code: "engine_timeout", message: "timed out", request_id: nil)
    end
    threshold = Pricing::Settings.current.breaker_threshold

    travel_to(@now) do
      @summer.update!(last_queried_at: @now)

      # One relevant Combination: each tick is fail + retry (2 sends).
      ticks_needed = (threshold + 1) / 2
      ticks_needed.times do
        SweepCombinations.call(
          engine:,
          breaker: EngineBreaker.current,
          rate_limiter: allowing_limiter
        )
        break if EngineBreaker.current.open?
      end

      assert EngineBreaker.current.open?
      blocked = PricingService.new(**AUTUMN, request_id: "blocked", engine: engine_raising).call
      assert_equal "engine_unavailable", blocked.code
    end
  end

  test "a successful cron send resets the shared breaker failure count" do
    fail_engine = Object.new
    fail_engine.define_singleton_method(:fetch) do |*|
      Result.failure(code: "engine_timeout", message: "timed out", request_id: "x")
    end
    success_engine = recording_engine([], "15000")
    threshold = Pricing::Settings.current.breaker_threshold

    travel_to(@now) do
      (threshold - 1).times do |i|
        PricingService.new(**SUMMER, request_id: "pre-#{i}", engine: fail_engine, rate_limiter: allowing_limiter).call
      end
      # Sweep a different Combination so Summer stays without a fresh Calculation.
      Calculation.delete_all
      Combination.update_all(last_queried_at: nil)
      @autumn.update!(last_queried_at: @now)

      SweepCombinations.call(
        engine: success_engine,
        breaker: EngineBreaker.current,
        rate_limiter: allowing_limiter
      )

      refute EngineBreaker.current.open?
      assert_equal 0, @summer.reload.calculations.count
      assert_equal 1, @autumn.reload.calculations.count

      # Failure count was cleared, so threshold more misses are needed to open.
      codes = threshold.times.map do |i|
        PricingService.new(**SUMMER, request_id: "post-#{i}", engine: fail_engine, rate_limiter: allowing_limiter).call.code
      end
      assert_equal ["engine_timeout"] * threshold, codes
      assert EngineBreaker.current.open?
    end
  end



  test "the sweep does not take the miss lock" do
    lock = Object.new
    lock.define_singleton_method(:try_acquire) { |*| raise "miss lock was taken" }

    travel_to(@now) do
      @summer.update!(last_queried_at: @now)
      assert_nothing_raised do
        SweepCombinations.call(
          engine: recording_engine([], "18000"),
          breaker: allowing_breaker,
          rate_limiter: allowing_limiter
        )
      end

      # Fresh row from the sweep is served without acquiring the miss lock.
      result = PricingService.new(
        **SUMMER,
        request_id: "req",
        engine: engine_raising,
        calculation_miss_lock: lock
      ).call
      assert result.success?
      assert_equal 18_000, result.value.rate
    end
  end

  test "SweepCombinationsJob completes in-process when nothing is due" do
    Combination.update_all(last_queried_at: nil)

    assert_nothing_raised do
      SweepCombinationsJob.perform_now
    end
  end

  private

  def settings_with(**overrides)
    env = overrides.transform_keys { |key| key.to_s.upcase }
    Pricing::Settings.load(ENV.to_h.merge(env))
  end

  def recording_engine(calls, rate)
    engine = Object.new
    engine.define_singleton_method(:fetch) do |combinations, timeout_seconds:, request_id:|
      list = combinations.is_a?(Array) ? combinations : [combinations]
      calls << list
      if list.one?
        Result.success(rate)
      else
        Result.success(
          list.map do |combination|
            EngineClient::Rate.new(
              period: combination.period,
              hotel: combination.hotel,
              room: combination.room,
              rate: rate
            )
          end
        )
      end
    end
    engine
  end

  def allowing_breaker
    breaker = Object.new
    breaker.define_singleton_method(:open?) { false }
    breaker.define_singleton_method(:run) { |&block| block.call }
    breaker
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

  def engine_raising
    engine = Object.new
    engine.define_singleton_method(:fetch) { |*| raise "engine was called" }
    engine
  end

  def open_shared_breaker
    engine = Object.new
    engine.define_singleton_method(:fetch) do |*|
      Result.failure(code: "engine_timeout", message: "timed out", request_id: "open")
    end
    limiter = allowing_limiter
    Pricing::Settings.current.breaker_threshold.times do |i|
      PricingService.new(**SUMMER, request_id: "open-#{i}", engine:, rate_limiter: limiter).call
    end
    assert EngineBreaker.current.open?
  end
end
