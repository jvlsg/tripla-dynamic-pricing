# One circuit breaker for every workload that calls the Engine.
# Stoplight stores it in Redis. A failed send counts. A successful send clears that count.
# Cool-off is Stoplight's own transition, compared to the application clock.
class EngineBreaker
  NAME = "engine"

  # The engine returns a Result. Raising this inside the breaker makes that
  # failure count, and the caller still branches on the Result.
  class SendFailed < StandardError
    attr_reader :result

    def initialize(result)
      @result = result
      super(result.message.to_s)
    end
  end

  def self.current
    new
  end

  def initialize(stoplight: Stoplight(NAME))
    @stoplight = stoplight
  end

  # Red means the breaker is still inside cool-off. Yellow means it will allow a send.
  def open?
    @stoplight.color == Stoplight::Color::RED
  end

  # Seconds until the breaker will allow another send. At least one.
  def retry_after
    deadline = @stoplight.state_store.state_snapshot.recovery_scheduled_after
    return cool_off_seconds unless deadline

    seconds = (deadline - Time.current).ceil
    seconds.positive? ? seconds : 1
  end

  # Runs the send through the breaker. on_red is the refusal returned when the
  # light is red, including when it turns red as this send starts. The breaker
  # does not choose that refusal.
  def run(on_red:)
    @stoplight.run do
      result = yield
      raise SendFailed.new(result) if result.failure?

      result
    end
  rescue SendFailed => error
    error.result
  rescue Stoplight::Error::RedLight
    on_red
  end

  private

  def cool_off_seconds
    Pricing::Settings.current.breaker_cool_off_minutes * 60
  end
end
