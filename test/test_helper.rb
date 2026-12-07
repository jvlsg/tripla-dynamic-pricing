ENV["RAILS_ENV"] = "test"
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
end
