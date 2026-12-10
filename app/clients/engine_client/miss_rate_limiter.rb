# The miss half of the Engine request budget, stored in Redis by Pause.
# One global identifier: every Combination spends the same token.
class EngineClient::MissRateLimiter < Pause::Action
  IDENTIFIER = "global"
  PERIOD_SECONDS = 86_400
  BLOCK_TTL = 86_400

  # scope is this action's Redis key namespace. Pause has one configuration
  # for the process; the cron budget is EngineClient::CronRateLimiter with its
  # own scope rather than a second Pause.configure.
  scope "miss"

  # period_seconds is the window those sends are counted over: 24h.
  # Once the count reaches max_allowed, Pause blocks the action for
  # block_ttl. The allowance does not trickle back during that block.
  check period_seconds: PERIOD_SECONDS,
        max_allowed: Pricing::Settings.current.miss_pause_cap,
        block_ttl: BLOCK_TTL

  def self.current
    new(IDENTIFIER)
  end

  # A POST that is going out. A timeout or an error response counts.
  # A request that never sends does not call this.
  def record_send
    increment!(1, Time.current.to_i)
  end
end
