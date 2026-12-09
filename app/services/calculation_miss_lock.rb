# One Redis lock per Combination, taken only by the sync path.
# The winner writes the outcome for waiters already blocked on that attempt.
# The key expires after the sync timeout, so a crashed winner does not stick.
class CalculationMissLock
  PAUSE_FOR = 0.02

  # Drop the lock only when its value is still the token that acquired it.
  UNLOCK = <<~LUA.freeze
    if redis.call("get", KEYS[1]) == ARGV[1] then
      return redis.call("del", KEYS[1])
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

    loop do
      token = SecureRandom.uuid
      # NX = Only set the key if it does not already exist. 
      # The value is the token required to unlock.
      # EX = expire timeout, so a crashed owner cannot hold the key.
      if @redis.set(combination_key, token, nx: true, ex: timeout_seconds)
        return hold(combination_key, token) { yield }
      end

      owner_token = @redis.get(combination_key)
      # Wait for the owner to record the outcome.
      return wait(combination, request_id, outcome_key(combination_key, owner_token), deadline) if owner_token
      return timeout_failure(request_id) if Time.current >= deadline

      # The key vanished between the NX attempt and the read. Try again.
      sleep PAUSE_FOR
    end
  end

  private

  # The block has already saved the Calculation. Redis keeps that record so a waiter
  # can rebuild it without reading the database.
  def hold(key, token)
    result = yield
    @redis.set(outcome_key(key, token), encode(result), ex: timeout_seconds)
    result
  ensure
    @redis.eval(UNLOCK, keys: [key], argv: [token])
  end

  def wait(combination, request_id, key, deadline)
    result = poll(key, request_id, deadline)
    log_joined(combination, result)
    result
  end

  # Poll the outcome key until it exists, or give up once the sync timeout has passed.
  # Worst case scenario of 10 poll attempts.
  def poll(key, request_id, deadline)
    loop do
      raw = @redis.get(key)
      return decode(raw, request_id) if raw
      return timeout_failure(request_id) if Time.current >= deadline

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
  def timeout_failure(request_id)
    LockErrors::TIMEOUT.failure(request_id:)
  end

  def log_joined(combination, result)
    fields = {
      combination_id: combination.id,
      period: combination.period,
      hotel: combination.hotel,
      room: combination.room
    }
    fields[:code] = result.code if result.failure?
    Rails.logger.info("joined pricing miss", **fields)
  end

  def timeout_seconds
    Pricing::Settings.current.sync_timeout_seconds
  end
end
