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
    with_winner_held_in_engine(rate_result) do |held|
      remaining_ms = redis.pttl(held.lock_key)
      assert_operator remaining_ms, :>, 1_000
      assert_operator remaining_ms, :<=, 2_000
      refute redis.set(held.lock_key, "other", nx: true, ex: 2)

      held.start_waiter_and_block_until_it_waits
      winner, waiter = held.resume_winner_then_waiter

      assert_equal [winner_call], held.fetch_calls
      assert_equal winner.value.id, waiter.value.id
      assert_equal 15_000, waiter.value.rate
      refute_same winner, waiter
    end
  end

  test "a waiter that reaches the sync timeout does not send" do
    with_winner_held_in_engine(rate_result) do |held|
      held.start_waiter_and_block_until_it_waits
      travel_to(Time.current + Pricing::Settings.current.sync_timeout_seconds + 1)
      waiter = held.resume_waiter

      assert_equal [winner_call], held.fetch_calls
      assert_equal(
        [LockErrors::TIMEOUT.code, LockErrors::TIMEOUT.message, "waiter"],
        [waiter.code, waiter.message, waiter.request_id]
      )
      assert_same LockErrors::TIMEOUT, waiter.error
      assert_operator redis.pttl(held.lock_key), :>, 0
    end
  end

  test "a waiter rebuilds the shared failure with its own request id" do
    failure = EngineErrors::INTERNAL_ERROR.failure(request_id: "winner")

    with_winner_held_in_engine(failure) do |held|
      held.start_waiter_and_block_until_it_waits
      winner, waiter = held.resume_winner_then_waiter

      assert_same failure, winner
      refute_same winner, waiter
      assert_equal [failure.code, failure.message, "waiter"], [waiter.code, waiter.message, waiter.request_id]
      assert_equal EngineErrors::INTERNAL_ERROR, waiter.error
      refute_same failure.error, waiter.error
      assert_equal [winner_call], held.fetch_calls
      assert_equal 0, Combination.find_by!(SUMMER).calculations.count
    end
  end

  # Summer and Winter take different locks, so both requests may sit inside fetch together.
  # Each fetch signals fetch_started, then blocks on let_fetch_return.
  # The example waits until both have signaled, checks the two Redis keys, then lets both return.
  test "two different combinations miss at the same time and each sends once" do
    fetch_started = Queue.new
    let_fetch_return = Queue.new
    fetch_calls = []
    engine = Object.new
    engine.define_singleton_method(:list_rates) do |combinations, timeout_seconds:, request_id:|
      fetch_calls << combinations
      fetch_started << true
      let_fetch_return.pop
      Result.success([
        EngineClient::Rate.new(
          period: combinations[:period],
          hotel: combinations[:hotel],
          room: combinations[:room],
          rate: 15_000
        )
      ])
    end

    threads = []
    begin
      threads = [SUMMER, WINTER].map do |triple|
        in_thread { PricingService.new(**triple, request_id: triple[:period], engine: engine).call }
      end
      2.times { raise "combination did not reach the engine" if fetch_started.pop(timeout: 2).nil? }

      keys = [SUMMER, WINTER].map { |triple| CalculationMissLock.key_for(Combination.find_by!(triple)) }
      refute_equal keys.first, keys.last
      assert keys.all? { |key| redis.exists?(key) }

      2.times { let_fetch_return << true }
      assert threads.map(&:value).all?(&:success?)
      assert_equal [SUMMER, WINTER].sort_by { |triple| triple[:period] }, fetch_calls.sort_by { |triple| triple[:period] }
    ensure
      2.times { let_fetch_return << true }
      threads.each(&:join)
    end
  end

  test "only the owning token extends the miss lock lease" do
    key = "pricing:miss-lock:lease"
    redis.set(key, "owner", nx: true, ex: 2)
    redis.pexpire(key, 400)

    assert_equal 0, redis.eval(CalculationMissLock::REFRESH, keys: [key], argv: ["other", 2])
    assert_operator redis.pttl(key), :<=, 400

    assert_equal 1, redis.eval(CalculationMissLock::REFRESH, keys: [key], argv: ["owner", 2])
    assert_operator redis.pttl(key), :>, 1_000
  ensure
    redis.del(key)
  end

  test "the holder keeps the lease while the engine call is in flight" do
    running = -> { Thread.list.count { |thread| thread.name == CalculationMissLock::LEASE_THREAD } }
    before = running.call

    with_winner_held_in_engine(rate_result) do
      deadline = Time.current + 1
      until running.call > before
        raise "lease thread did not start" if Time.current >= deadline

        sleep 0.01
      end
    end
  end

  # The first freshness read caches "no row" for this request. Another request
  # commits a Calculation before the winner sends. The re-read has to see it.
  test "a cached miss serves the calculation another request stored" do
    engine = Object.new
    engine.define_singleton_method(:list_rates) { |*, **| raise "engine was called" }
    test_case = self
    lock = Object.new
    lock.define_singleton_method(:try_acquire) do |locked, request_id:, &block|
      test_case.in_thread do
        Combination.find(locked.id).calculations.create!(rate: 15_000, calculated_at: Time.current.utc)
      end.value
      # Same request, same timestamp: the cache still says there is no row.
      raise "query cache did not hide the stored calculation" if locked.current_calculation(Time.current)

      block.call
    end

    now = Time.utc(2026, 11, 29, 9, 0, 0)
    result = travel_to(now) do
      Rails.application.executor.wrap do
        PricingService.new(
          **SUMMER,
          request_id: "second",
          engine: engine,
          calculation_miss_lock: lock
        ).call
      end
    end

    assert result.success?
    assert_equal 15_000, result.value.rate
  end

  test "a fresh calculation does not take the lock" do
    combination = Combination.find_by!(SUMMER)
    combination.calculations.create!(rate: 15_000, calculated_at: Time.current)
    engine = Object.new
    engine.define_singleton_method(:list_rates) { raise "engine was called" }

    result = PricingService.new(**SUMMER, request_id: "req", engine: engine).call

    assert result.success?
    assert_equal 15_000, result.value.rate
    refute redis.exists?(CalculationMissLock.key_for(combination))
  end

  # A request runs on its own thread and its own database connection.
  # The executor is what allows ActiveRecord on a thread the test did not start.
  # release_connection returns that connection to the pool when the request ends.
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

  def rate_result
    Result.success([
      EngineClient::Rate.new(
        period: "Summer",
        hotel: "FloatingPointResort",
        room: "SingletonRoom",
        rate: 15_000
      )
    ])
  end

  # Yields once the Summer winner holds the Redis lock and is blocked inside Engine#fetch.
  # The lock and the recorded outcome stay in Redis. SleepGateLock replaces only the
  # waiter's poll sleep, so the example decides when that wait continues.
  def with_winner_held_in_engine(result, &block)
    WinnerHeldInEngine.hold(self, result, &block)
  end

  # One in-flight Summer miss, frozen inside the fake Engine.
  #
  # hold starts the winner thread and yields only after fetch is blocked.
  # start_waiter_and_block_until_it_waits starts the second request and returns
  # once that request has lost the lock and is blocked in its poll sleep.
  # resume_winner lets fetch return, so the winner stores the outcome and releases the lock.
  # resume_waiter lets the poll sleep return, so the waiter reads that outcome or times out.
  # resume_winner_then_waiter does those two releases in that order: the outcome must be
  # written before the waiter looks for it.
  # hold always calls unblock_threads afterwards, so a failed assertion cannot leave either
  # thread parked on a queue.
  class WinnerHeldInEngine
    attr_reader :fetch_calls, :lock_key

    def self.hold(test, result)
      held = nil
      held = new(test, result)
      held.wait_until_winner_blocks_in_fetch
      yield held
    ensure
      held&.unblock_threads
    end

    def initialize(test, result)
      @test = test
      @fetch_calls = []
      @fetch_started = Queue.new
      @let_fetch_return = Queue.new
      @lock = SleepGateLock.new
      @engine = engine_for(result)
      @winner = test.in_thread { service("winner").call }
    end

    # Returns once the winner has acquired the lock and called fetch.
    # Raises the winner's exception if that thread died first.
    def wait_until_winner_blocks_in_fetch
      unless @fetch_started.pop(timeout: 2)
        raise @winner.value if @winner.status == false

        raise "winner did not reach the engine"
      end

      @lock_key = CalculationMissLock.key_for(Combination.find_by!(SUMMER))
    end

    # Starts the waiter thread and returns once it is blocked in the poll sleep.
    # Raises the waiter's exception if that thread died before reaching the sleep.
    def start_waiter_and_block_until_it_waits
      @waiter = @test.in_thread { service("waiter").call }
      return if @lock.waiter_blocked_in_sleep.pop(timeout: 2)

      raise @waiter.value if @waiter.status == false

      raise "waiter did not reach the lock wait"
    end

    # Lets fetch return, then lets the waiter leave its poll sleep.
    # The winner's Result is first because it writes the outcome the waiter reads.
    def resume_winner_then_waiter
      [resume_winner, resume_waiter]
    end

    # Unblocks fetch and waits until the winner thread has finished the request.
    def resume_winner
      @let_fetch_return << true
      @winner.value
    end

    # Unblocks the poll sleep and waits until the waiter thread has finished the request.
    def resume_waiter
      @lock.let_sleep_return
      @waiter.value
    end

    # Unsticks a thread still blocked in fetch or in the poll sleep, then joins both.
    # An extra queue token is harmless when that thread already finished.
    def unblock_threads
      return if @unblocked

      @unblocked = true
      @let_fetch_return << true
      @winner&.join
      @lock.let_sleep_return
      @waiter&.join
    end

    private

    def service(request_id)
      PricingService.new(**SUMMER, request_id: request_id, engine: @engine, calculation_miss_lock: @lock)
    end

    # fetch records the call, signals that the winner is inside the Engine, then blocks
    # until the example lets it return the given result.
    def engine_for(result)
      fetch_started = @fetch_started
      let_fetch_return = @let_fetch_return
      fetch_calls = @fetch_calls
      engine = Object.new
      engine.define_singleton_method(:list_rates) do |combinations, timeout_seconds:, request_id:|
        fetch_calls << [combinations, timeout_seconds, request_id]
        fetch_started << true
        let_fetch_return.pop
        result
      end
      engine
    end
  end

  # The real lock, except the waiter's poll sleep blocks on a queue instead of sleeping 20 ms.
  # The first sleep signals waiter_blocked_in_sleep and waits for let_sleep_return.
  # A later sleep fails the example: after the gate opens, the waiter should return, not poll again.
  class SleepGateLock < CalculationMissLock
    def initialize
      super
      @waiter_blocked_in_sleep = Queue.new
      @let_sleep_return = Queue.new
      @sleep_returned = false
    end

    def waiter_blocked_in_sleep
      @waiter_blocked_in_sleep
    end

    def let_sleep_return
      @let_sleep_return << true
    end

    def sleep(_seconds)
      raise "waiter polled again after the sleep gate opened" if @sleep_returned

      @waiter_blocked_in_sleep << true
      @let_sleep_return.pop
      @sleep_returned = true
    end
  end
end
