# After exhausting the service's daily cap, a miss returns 503 rate_pending and
# does not send requests to the Engine. A stored Calculation is still served, and that request does
# not send requests to the Engine either.

live = ENV["LIVE_STACK"] == "1" && ENV["RAILS_ENV"] != "test"
unless live
  if $PROGRAM_NAME == __FILE__
    warn "Run inside interview-dev: docker compose exec -T interview-dev ./bin/live-test"
    exit 1
  end

  return
end

ENV["RAILS_ENV"] ||= "development"
require_relative "../../config/environment"
require "minitest/autorun"
require "json"
require "net/http"

class MissPauseCapReturnsRatePendingTest < Minitest::Test
  COLD = { period: "Autumn", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze
  FRESH = { period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze
  STORED_RATE = 15_000

  def test_blocked_miss_does_not_send_and_a_stored_rate_is_served
    Combination::Catalog.seed!
    cold = combination(**COLD)
    fresh = combination(**FRESH)
    cold.calculations.delete_all
    fresh.calculations.delete_all
    stored = fresh.calculations.create!(rate: STORED_RATE, calculated_at: Time.current.utc)

    if EngineClient::Breaker.current.open?
      flunk "The engine breaker is open. A cold miss would be engine_unavailable, not rate_pending."
    end

    with_miss_block do
      sends_before = miss_sends
      cold_response = get_pricing(**COLD)
      fresh_response = get_pricing(**FRESH)
      sends_after = miss_sends
      detail = report(cold_response, fresh_response, sends_before, sends_after)

      assert_equal 503, cold_response.code.to_i, detail
      assert_equal "rate_pending", error_code(cold_response), detail
      interval = Pricing::Settings.current.refresh_interval_minutes * 60
      retry_after = Integer(cold_response["Retry-After"], exception: false)
      assert (1..interval).cover?(retry_after), detail

      assert_equal 200, fresh_response.code.to_i, detail
      assert_equal stored.rate.to_s, JSON.parse(fresh_response.body)["rate"], detail
      assert_equal sends_before, sends_after, detail
    end
  end

  private

  def combination(period:, hotel:, room:)
    Combination.find_by!(period:, hotel:, room:)
  end

  # block_for is the key the cap writes. unblock also deletes the send history.
  def with_miss_block
    action = EngineClient::MissRateLimiter.current
    key = "b:|#{action.scope}|"
    member = action.identifier
    previous_score = redis.zscore(key, member)
    armed = false
    action.block_for(EngineClient::MissRateLimiter::BLOCK_TTL)
    armed = true
    yield
  ensure
    if armed
      if previous_score.nil?
        redis.zrem(key, member)
      else
        redis.zadd(key, previous_score, member)
      end
    end
  end

  def miss_sends
    action = EngineClient::MissRateLimiter.current
    Pause.adapter.key_history(action.scope, action.identifier).sum(&:count)
  end

  def get_pricing(period:, hotel:, room:)
    uri = URI::HTTP.build(
      host: "127.0.0.1",
      port: Integer(ENV.fetch("PORT", "3000")),
      path: "/api/v1/pricing",
      query: URI.encode_www_form(period:, hotel:, room:)
    )
    Net::HTTP.start(uri.host, uri.port, open_timeout: 2, read_timeout: 15) do |http|
      http.get(uri.request_uri)
    end
  end

  def error_code(response)
    JSON.parse(response.body).dig("error", "code")
  rescue JSON::ParserError, TypeError
    nil
  end

  def report(cold_response, fresh_response, sends_before, sends_after)
    [
      "miss sends #{sends_before} -> #{sends_after}",
      "cold #{compact_body(cold_response)}",
      "fresh #{compact_body(fresh_response)}"
    ].join("\n")
  end

  def compact_body(response)
    "HTTP #{response.code} #{response.body.to_s.gsub(/[[:space:]]/, "")[0, 180]}"
  end

  def redis
    Rails.application.config.x.redis
  end
end
