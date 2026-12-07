require "test_helper"

class CalculationMissLockTest < ActiveSupport::TestCase
  # Threads need committed rows. The per-test transaction rollback would hide the seed
  # from the other thread.
  self.use_transactional_tests = false

  SUMMER = { period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze
  WINTER = { period: "Winter", hotel: "GitawayHotel", room: "BooleanTwin" }.freeze

  teardown do
    Calculation.delete_all
    Combination.update_all(last_queried_at: nil)
  end

  test "overlapping misses for one combination share one post" do
    contend(Result.success("15000")) do |miss|
      remaining_ms = redis.pttl(miss.key)
      assert_operator remaining_ms, :>, 1_000
      assert_operator remaining_ms, :<=, 2_000
      refute redis.set(miss.key, "other", nx: true, ex: 2)

      miss.park_waiter
      winner, waiter = miss.finish

      assert_equal [winner_call], miss.calls
      assert_equal winner.value.id, waiter.value.id
      assert_equal 15_000, waiter.value.rate
      refute_same winner, waiter
    end
  end

  test "a waiter that reaches the sync timeout does not send" do
    contend(Result.success("15000")) do |miss|
      miss.park_waiter
      travel_to(Time.current + Pricing::Settings.current.sync_timeout_seconds + 1)
      waiter = miss.release_waiter

      assert_equal [winner_call], miss.calls
      assert_equal ["engine_timeout", "The pricing model did not respond in time.", "waiter"],
        [waiter.code, waiter.message, waiter.request_id]
      assert_operator redis.pttl(miss.key), :>, 0
    end
  end

  test "a waiter rebuilds the shared failure with its own request id" do
    failure = EngineClient.failure("engine_error", "winner")

    contend(failure) do |miss|
      miss.park_waiter
      winner, waiter = miss.finish

      assert_same failure, winner
      refute_same winner, waiter
      assert_equal [failure.code, failure.message, "waiter"], [waiter.code, waiter.message, waiter.request_id]
      assert_equal [winner_call], miss.calls
      assert_equal 0, Combination.find_by!(SUMMER).calculations.count
    end
  end

  test "two different combinations miss at the same time and each sends once" do
    entered = Queue.new
    release = Queue.new
    calls = []
    engine = Object.new
    engine.define_singleton_method(:fetch) do |combinations, timeout_seconds:, request_id:|
      calls << combinations
      entered << true
      release.pop
      Result.success("15000")
    end

    threads = []
    begin
      threads = [SUMMER, WINTER].map do |triple|
        in_thread { PricingService.new(**triple, request_id: triple[:period], engine: engine).call }
      end
      2.times { raise "combination did not send" if entered.pop(timeout: 2).nil? }

      keys = [SUMMER, WINTER].map { |triple| CalculationMissLock.key_for(Combination.find_by!(triple)) }
      refute_equal keys.first, keys.last
      assert keys.all? { |key| redis.exists?(key) }

      2.times { release << true }
      assert threads.map(&:value).all?(&:success?)
      assert_equal [SUMMER, WINTER].sort_by { |triple| triple[:period] }, calls.sort_by { |triple| triple[:period] }
    ensure
      2.times { release << true }
      threads.each(&:join)
    end
  end

  test "a fresh calculation does not take the lock" do
    combination = Combination.find_by!(SUMMER)
    combination.calculations.create!(rate: 15_000, calculated_at: Time.current)
    engine = Object.new
    engine.define_singleton_method(:fetch) { raise "engine was called" }

    result = PricingService.new(**SUMMER, request_id: "req", engine: engine).call

    assert result.success?
    assert_equal 15_000, result.value.rate
    refute redis.exists?(CalculationMissLock.key_for(combination))
  end

  def in_thread(&work)
    Thread.new do
      Rails.application.executor.wrap(&work)
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end
  end

  private

  def redis
    Rails.application.config.x.redis
  end

  def winner_call
    [SUMMER, Pricing::Settings.current.sync_timeout_seconds, "winner"]
  end

  def contend(result, &block)
    ContendedMiss.open(self, result, &block)
  end

  # Holds the winner inside the Engine and parks the waiter on the lock.
  # The sleep is the only stand-in; the lock and the outcome stay in Redis.
  class ContendedMiss
    attr_reader :calls, :key

    def self.open(test, result)
      miss = nil
      miss = new(test, result)
      miss.wait_until_held
      yield miss
    ensure
      miss&.close
    end

    def initialize(test, result)
      @test = test
      @calls = []
      @entered = Queue.new
      @release_engine = Queue.new
      @lock = PausingLock.new
      @engine = engine_for(result)
      @winner = test.in_thread { service("winner").call }
    end

    def wait_until_held
      unless @entered.pop(timeout: 2)
        raise @winner.value if @winner.status == false

        raise "winner did not reach the engine"
      end

      @key = CalculationMissLock.key_for(Combination.find_by!(SUMMER))
    end

    def park_waiter
      @waiter = @test.in_thread { service("waiter").call }
      return if @lock.arrived.pop(timeout: 2)

      raise @waiter.value if @waiter.status == false

      raise "waiter did not join the lock"
    end

    def finish
      [release_winner, release_waiter]
    end

    def release_winner
      @release_engine << true
      @winner.value
    end

    def release_waiter
      @lock.open_gate
      @waiter.value
    end

    def close
      return if @closed

      @closed = true
      @release_engine << true
      @winner&.join
      @lock.open_gate
      @waiter&.join
    end

    private

    def service(request_id)
      PricingService.new(**SUMMER, request_id: request_id, engine: @engine, calculation_miss_lock: @lock)
    end

    def engine_for(result)
      entered = @entered
      release = @release_engine
      calls = @calls
      engine = Object.new
      engine.define_singleton_method(:fetch) do |combinations, timeout_seconds:, request_id:|
        calls << [combinations, timeout_seconds, request_id]
        entered << true
        release.pop
        result
      end
      engine
    end
  end

  class PausingLock < CalculationMissLock
    def initialize
      super
      @arrived = Queue.new
      @gate = Queue.new
      @opened = false
    end

    def arrived
      @arrived
    end

    def open_gate
      @gate << true
    end

    def sleep(_seconds)
      raise "waiter kept polling" if @opened

      @arrived << true
      @gate.pop
      @opened = true
    end
  end
end
