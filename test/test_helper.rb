ENV["RAILS_ENV"] = "test"

# The local-fast compose file shortens these windows. The suite asserts the
# defaults, so a test run inside that container still sees the defaults.
require_relative "../config/pricing/settings"
Pricing::Settings::KEYS.each_value { |key, _default| ENV.delete(key) }

require_relative "../config/environment"
require "rails/test_help"
require "minitest/mock"
require "webmock/minitest"

# The suite never calls the live Engine. WebMock is the HTTP interceptor.
WebMock.disable_net_connect!

class ActiveSupport::TestCase
  # One worker so examples do not share the test Redis index.
  # Rails replaces the count above when PARALLEL_WORKERS is set.
  ENV["PARALLEL_WORKERS"] = "1"
  parallelize(workers: 1)

  setup do
    Combination::Catalog.seed!
    Rails.application.config.x.redis.flushdb
  end

  def with_rate_limit(limiter, max_allowed)
    original = limiter.checks.dup
    limiter.checks = [
      Pause::PeriodCheck.new(limiter::PERIOD_SECONDS, max_allowed, limiter::BLOCK_TTL)
    ]
    yield
  ensure
    limiter.checks = original
  end

  # Records threshold failures on the shared Stoplight. Does not spend a Pause action.
  def force_open_engine_breaker
    light = Stoplight(EngineClient::Breaker::NAME)
    Pricing::Settings.current.breaker_threshold.times do
      light.run { raise "failed send" }
    rescue StandardError
      nil
    end
  end
end
