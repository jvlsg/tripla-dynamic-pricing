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

      SweepCombinations.call(engine:)
    end

    assert_equal [@summer], calls.map(&:first)
    assert_equal [15_000], @summer.calculations.order(:id).pluck(:rate)
    assert_instance_of Integer, @summer.calculations.first.rate
    assert_equal 0, @autumn.calculations.count
    assert_equal 0, @winter.calculations.count
    assert_no_engine_post
  end

  test "an empty relevant set sends nothing" do
    calls = []
    engine = recording_engine(calls, "15000")
    Combination.update_all(last_queried_at: nil)

    travel_to(@now) do
      SweepCombinations.call(engine:)
    end

    assert_empty calls
    assert_no_engine_post
  end

  test "a relevant set larger than the batch size is split and each ask uses the cron timeout" do
    calls = []
    timeouts = []
    request_ids = []
    engine = recording_engine(calls, "15000", timeouts:, request_ids:)

    travel_to(@now) do
      Combination.find_each { |combination| combination.update!(last_queried_at: @now) }

      SweepCombinations.call(engine:, settings: settings_with(batch_size: 2))
    end

    assert_operator calls.size, :>, 1
    assert calls.all? { |batch| batch.size <= 2 }
    assert_equal Combination.count, calls.sum(&:size)
    assert_equal [Pricing::Settings.current.cron_timeout_seconds], timeouts.uniq
    assert_equal [nil], request_ids.uniq
    assert_no_engine_post
  end

  test "each matched integer rate is stored even when the amount is unchanged" do
    calls = []
    engine = recording_engine(calls, 15_000)

    travel_to(@now) do
      @summer.update!(last_queried_at: @now)
      existing = @summer.calculations.create!(rate: 15_000, calculated_at: @now - 1.minute)

      SweepCombinations.call(engine:)

      assert_equal 2, @summer.calculations.count
      newest = @summer.current_calculation(@now)
      assert_equal 15_000, newest.rate
      refute_equal existing.id, newest.id
    end
  end

  test "a shorter list stores only the rates it can match" do
    calls = []
    engine = recording_engine(calls, outcomes: [rates_for(@summer, 15_000)])

    travel_to(@now) do
      @summer.update!(last_queried_at: @now)
      @autumn.update!(last_queried_at: @now)

      SweepCombinations.call(engine:, settings: settings_with(batch_size: 2))
    end

    assert_equal [15_000], @summer.calculations.order(:id).pluck(:rate)
    assert_equal 0, @autumn.calculations.count
    assert_equal 1, calls.size
  end

  test "a failed batch is retried once" do
    calls = []
    engine = recording_engine(
      calls,
      outcomes: [
        Result.failure(code: "engine_timeout", message: "timed out", request_id: nil),
        rates_for(@summer, 17_000)
      ]
    )

    travel_to(@now) do
      @summer.update!(last_queried_at: @now)
      SweepCombinations.call(engine:)
    end

    assert_equal 2, calls.size
    assert_equal @summer, calls.first.first
    assert_equal [17_000], @summer.calculations.order(:id).pluck(:rate)
    assert_no_engine_post
  end

  test "a successful batch stays stored when a later batch fails after retry" do
    calls = []
    build_rates = method(:rates_for)
    engine = Object.new
    engine.define_singleton_method(:list_rates) do |combinations, **|
      calls << combinations
      first = combinations.first
      if first.period == "Summer"
        build_rates.call(first, 15_000)
      else
        Result.failure(code: "engine_error", message: "down", request_id: nil)
      end
    end

    travel_to(@now) do
      @summer.update!(last_queried_at: @now)
      @autumn.update!(last_queried_at: @now)

      SweepCombinations.call(engine:, settings: settings_with(batch_size: 1))
    end

    assert_equal [15_000], @summer.calculations.order(:id).pluck(:rate)
    assert_equal 0, @autumn.calculations.count
    assert_equal 3, calls.size
    assert_no_engine_post
  end

  test "a failed tick leaves a still-fresh Calculation available to readers" do
    failure = Result.failure(code: "engine_timeout", message: "timed out", request_id: nil)
    engine = recording_engine([], outcomes: [failure, failure])

    travel_to(@now) do
      fresh = @summer.calculations.create!(rate: 14_000, calculated_at: @now - 1.minute)
      @summer.update!(last_queried_at: @now)

      SweepCombinations.call(engine:)

      assert_equal fresh, @summer.current_calculation(@now)
    end
  end

  test "a spent cron budget from the client stops the tick" do
    calls = []
    build_rates = method(:rates_for)
    engine = Object.new
    engine.define_singleton_method(:list_rates) do |combinations, **|
      calls << combinations
      if combinations.first.period == "Summer"
        build_rates.call(combinations.first, 15_000)
      else
        Result.failure(code: EngineClient::BUDGET_SPENT, message: "spent", request_id: nil)
      end
    end

    travel_to(@now) do
      @summer.update!(last_queried_at: @now)
      @autumn.update!(last_queried_at: @now)
      @winter.update!(last_queried_at: @now)

      SweepCombinations.call(engine:, settings: settings_with(batch_size: 1))
    end

    assert_equal [15_000], @summer.calculations.order(:id).pluck(:rate)
    assert_equal [[@summer], [@autumn]], calls
    assert_equal 0, @winter.calculations.count
    assert_no_engine_post
  end

  test "engine_unavailable from the client stops the tick" do
    calls = []
    engine = Object.new
    engine.define_singleton_method(:list_rates) do |combinations, **|
      calls << combinations
      Result.failure(
        code: "engine_unavailable",
        message: EngineClient::MESSAGES.fetch("engine_unavailable"),
        request_id: nil
      )
    end

    travel_to(@now) do
      @summer.update!(last_queried_at: @now)
      @autumn.update!(last_queried_at: @now)

      SweepCombinations.call(engine:, settings: settings_with(batch_size: 1))
    end

    assert_equal [[@summer]], calls
    assert_equal 0, @summer.calculations.count
    assert_equal 0, @autumn.calculations.count
    assert_no_engine_post
  end

  test "SweepCombinationsJob completes in-process when nothing is due" do
    Combination.update_all(last_queried_at: nil)

    assert_nothing_raised do
      SweepCombinationsJob.perform_now
    end
    assert_no_engine_post
  end

  private

  def settings_with(**overrides)
    env = overrides.transform_keys { |key| key.to_s.upcase }
    Pricing::Settings.load(ENV.to_h.merge(env))
  end

  # Always-success when +amount+ is given. Pass +outcomes+ for scripted Results.
  def recording_engine(calls, amount = nil, timeouts: nil, request_ids: nil, outcomes: nil)
    build_rates = method(:rates_for_list)
    engine = Object.new
    engine.define_singleton_method(:list_rates) do |combinations, timeout_seconds:, request_id:|
      list = Array(combinations)
      calls << list
      timeouts << timeout_seconds if timeouts
      request_ids << request_id if request_ids

      next outcomes.shift if outcomes

      build_rates.call(list, amount)
    end
    engine
  end

  def rates_for(combination, amount)
    rates_for_list([combination], amount)
  end

  def rates_for_list(list, amount)
    Result.success(
      list.map do |combination|
        EngineClient::Rate.new(
          period: combination.period,
          hotel: combination.hotel,
          room: combination.room,
          rate: amount.is_a?(Integer) ? amount : Integer(amount)
        )
      end
    )
  end

  def assert_no_engine_post
    assert_not_requested :post, %r{/pricing}
  end
end
