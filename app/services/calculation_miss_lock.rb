# One Redis lock per Combination, taken only by the sync path.
# The winner writes the outcome for waiters already blocked on that attempt.
# Acquire and the owner read are one script, so a waiter cannot miss the
# holder between two commands.
# The key expires after the sync timeout. The holder refreshes that lease
# until it returns, so a crashed winner does not stick and a live call is
# not overtaken while it is still talking to the Engine.
class CalculationMissLock
  PAUSE_FOR = 0.02
  LEASE_THREAD = "miss-lock-refresh"

  # Drop the lock only when its value is still the token that acquired it.
  UNLOCK = <<~LUA.freeze
    if redis.call("get", KEYS[1]) == ARGV[1] then
      return redis.call("del", KEYS[1])
    else
      return 0
    end
  LUA

  # Set the key, or read whoever holds it. One script: another client cannot
  # unlock in the gap that two separate commands would leave.
  ACQUIRE = <<~LUA.freeze
    if redis.call("set", KEYS[1], ARGV[1], "NX", "EX", ARGV[2]) then
      return {1, ARGV[1]}
    end
    return {0, redis.call("get", KEYS[1])}
  LUA

  # Extend the lease only for the token that still owns the key.
  REFRESH = <<~LUA.freeze
    if redis.call("get", KEYS[1]) == ARGV[1] then
      return redis.call("expire", KEYS[1], ARGV[2])
    else
      return 0
    end
  LUA

  def self.key_for(combination)
    "pricing:miss-lock:#{combination.id}"
  end

  def initialize(redis: Rails.application.config.x.redis)
    @redis = redis
  end

  # The caller that sets the key runs the block and records its Result.
  # Anyone else waits on that attempt, or times out without sending.
  def try_acquire(combination, request_id:)
    combination_key = self.class.key_for(combination)
    deadline = Time.current + timeout_seconds
    attempt = 0

    loop do
      attempt += 1
      token = SecureRandom.uuid
      acquired, owner_token = acquire(combination_key, token)
      if acquired
        log_event("acquired pricing miss lock", combination, request_id, attempt: attempt, token: token)
        return hold(combination_key, token, combination, request_id) { yield }
      end

      if owner_token
        return wait(combination, request_id, owner_token, deadline)
      end

      # The key was already gone, so this attempt did not overlap a holder.
      log_event("pricing miss lock missing", combination, request_id, attempt: attempt)
      return timeout_failure(combination, request_id) if Time.current >= deadline

      sleep PAUSE_FOR
    end
  end

  private

  def acquire(key, token)
    status, owner = @redis.eval(ACQUIRE, keys: [key], argv: [token, timeout_seconds])
    [status.to_i == 1, owner]
  end

  # The block has already saved the Calculation. Redis keeps that record so a waiter
  # can rebuild it without reading the database.
  def hold(key, token, combination, request_id)
    refresher = nil
    refresher = start_lease_refresh(key, token, combination, request_id)
    result = yield
    store_outcome(key, token, result, combination, request_id)
    result
  ensure
    stop_lease_refresh(refresher)
    release_lock(key, token, combination, request_id)
  end

  # Refresh well inside the lease. A stall longer than the timeout can still
  # drop the key; the lost-lease log is that case.
  def start_lease_refresh(key, token, combination, request_id)
    wakeup = Queue.new
    interval = timeout_seconds / 4.0
    fields = combination_fields(combination, request_id).merge(token: token)
    thread = Thread.new do
      Thread.current.name = LEASE_THREAD
      Thread.current.report_on_exception = false
      loop do
        break if wakeup.pop(timeout: interval)

        refreshed = @redis.eval(REFRESH, keys: [key], argv: [token, timeout_seconds])
        unless refreshed.to_i == 1
          Rails.logger.warn("pricing miss lock lost", **fields)
          break
        end
      end
    rescue StandardError => error
      Rails.logger.warn(
        "pricing miss lock refresh failed",
        **fields,
        error_class: error.class.name
      )
    end
    [wakeup, thread]
  end

  def stop_lease_refresh(refresher)
    return unless refresher

    wakeup, thread = refresher
    wakeup << true
    thread.join
  end

  def store_outcome(key, token, result, combination, request_id)
    @redis.set(outcome_key(key, token), encode(result), ex: timeout_seconds)
    extra = if result.success?
      { calculation_id: result.value.id }
    else
      { code: result.code }
    end
    log_event("stored pricing miss outcome", combination, request_id, token: token, **extra)
  end

  def release_lock(key, token, combination, request_id)
    deleted = @redis.eval(UNLOCK, keys: [key], argv: [token])
    log_event(
      "released pricing miss lock",
      combination,
      request_id,
      token: token,
      released: deleted.to_i == 1
    )
  end

  def wait(combination, request_id, owner_token, deadline)
    log_event("waiting on pricing miss lock", combination, request_id, owner_token: owner_token)
    result = poll(
      outcome_key(self.class.key_for(combination), owner_token),
      combination,
      request_id,
      deadline
    )
    log_joined(combination, request_id, result)
    result
  end

  # Poll the outcome key until it exists, or give up once the sync timeout has passed.
  def poll(key, combination, request_id, deadline)
    loop do
      raw = @redis.get(key)
      return decode(raw, request_id) if raw
      return timeout_failure(combination, request_id) if Time.current >= deadline

      sleep PAUSE_FOR
    end
  end

  def outcome_key(lock_key, token)
    "#{lock_key}:#{token}"
  end

  # Success stores the saved Calculation. Failure stores code and message, not request_id.
  def encode(result)
    payload = if result.success?
      { calculation: result.value.as_json }
    else
      { code: result.code, message: result.message }
    end
    JSON.generate(payload)
  end

  # Rebuild the Calculation from the stored attributes, or a Failure for this
  # request. The error is a new object with the stored code and message.
  # Equality is the code, so it still matches the constant the winner returned.
  def decode(raw, request_id)
    payload = JSON.parse(raw)
    if payload.key?("calculation")
      Result.success(Calculation.instantiate(payload["calculation"]))
    else
      Result::Error.new(code: payload["code"], message: payload["message"]).failure(request_id:)
    end
  end

  # The waiter never called the Engine. This is the lock giving up, not a send
  # that went out and did not finish.
  def timeout_failure(combination, request_id)
    log_event("pricing miss lock timed out", combination, request_id)
    LockErrors::TIMEOUT.failure(request_id:)
  end

  def log_joined(combination, request_id, result)
    fields = combination_fields(combination, request_id)
    fields[:code] = result.code if result.failure?
    Rails.logger.info("joined pricing miss", **fields)
  end

  def log_event(message, combination, request_id, **extra)
    Rails.logger.info(message, **combination_fields(combination, request_id), **extra)
  end

  def combination_fields(combination, request_id)
    {
      request_id: request_id,
      combination_id: combination.id,
      period: combination.period,
      hotel: combination.hotel,
      room: combination.room
    }
  end

  def timeout_seconds
    Pricing::Settings.current.sync_timeout_seconds
  end
end
