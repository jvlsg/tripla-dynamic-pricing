# While the engine breaker is open, a cold miss returns 503 engine_unavailable
# and does not send. A stored Calculation is still served, and that request
# does not send either.
# This container cannot stop rate-api. The test opens the shared breaker and
# clears it after.
#
#   docker compose exec -T interview-dev ./bin/live-test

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

class OpenBreakerReturnsEngineUnavailableTest < Minitest::Test
  COLD = { period: "Autumn", hotel: "GitawayHotel", room: "SingletonRoom" }.freeze
  FRESH = { period: "Summer", hotel: "GitawayHotel", room: "SingletonRoom" }.freeze
  STORED_RATE = 15_000

  def test_open_breaker_does_not_send_and_a_stored_rate_is_served
    Combination::Catalog.seed!
    cold = combination(**COLD)
    fresh = combination(**FRESH)
    cold.calculations.delete_all
    fresh.calculations.delete_all
    stored = fresh.calculations.create!(rate: STORED_RATE, calculated_at: Time.current.utc)
    already_open = EngineClient::Breaker.current.open?

    with_open_breaker do
      sends_before = miss_sends
      cold_response = get_pricing(**COLD)
      fresh_response = get_pricing(**FRESH)
      sends_after = miss_sends
      detail = report(cold_response, fresh_response, sends_before, sends_after)

      assert_equal 503, cold_response.code.to_i, detail
      assert_equal "engine_unavailable", error_code(cold_response), detail
      cool_off = Pricing::Settings.current.breaker_cool_off_minutes * 60
      retry_after = Integer(cold_response["Retry-After"], exception: false)
      assert (1..cool_off).cover?(retry_after), detail

      assert_equal 200, fresh_response.code.to_i, detail
      assert_equal stored.rate.to_s, JSON.parse(fresh_response.body)["rate"], detail
      assert_equal sends_before, sends_after, detail
    end

    refute EngineClient::Breaker.current.open? unless already_open
  end

  private

  def combination(period:, hotel:, room:)
    Combination.find_by!(period:, hotel:, room:)
  end

  # Threshold failures on the shared Stoplight, same as a stopped rate-api.
  # clear removes that light's metadata, including the cool-off.
  def with_open_breaker
    light = Stoplight(EngineClient::Breaker::NAME)
    already_open = EngineClient::Breaker.current.open?
    unless already_open
      Pricing::Settings.current.breaker_threshold.times do
        light.run { raise "failed send" }
      rescue StandardError
        nil
      end
    end
    yield
  ensure
    light.state_store.clear if light && !already_open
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
end
