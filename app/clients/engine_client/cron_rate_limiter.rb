# The cron half of the Engine request budget, stored in Redis by Pause.
# Same Pause configuration as the miss action; a different scope.
class EngineClient::CronRateLimiter < Pause::Action
  IDENTIFIER = "global"
  PERIOD_SECONDS = 86_400
  BLOCK_TTL = 86_400

  scope "cron"

  check period_seconds: PERIOD_SECONDS,
        max_allowed: Pricing::Settings.current.cron_pause_cap,
        block_ttl: BLOCK_TTL

  def self.current
    new(IDENTIFIER)
  end

  # A POST that is going out. A timeout or an error response counts.
  # A short-circuit that never sends does not call this.
  def record_send
    increment!(1, Time.current.to_i)
  end
end
