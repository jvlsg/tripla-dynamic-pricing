# Twenty concurrent GETs for one cold Combination share the lock, and a single request is sent.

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
require "net/http"

class ConcurrentRequestsShareOneMissLockTest < Minitest::Test
  PERIOD = "Summer"
  HOTEL = "FloatingPointResort"
  ROOM = "SingletonRoom"
  CONCURRENCY = 20

  def test_concurrent_gets_share_one_miss_send
    Combination::Catalog.seed!
    combination = Combination.find_by!(period: PERIOD, hotel: HOTEL, room: ROOM)
    assert_can_send

    combination.calculations.delete_all
    combination.update!(last_queried_at: nil)

    sends_before = miss_sends
    responses = request_together
    rows = stored_calculations(combination)
    sends_after = miss_sends
    detail = report(responses, rows, sends_before, sends_after)

    assert_equal sends_before + 1, sends_after, detail
    refute redis.exists?(PricingService::MissLock.lock_key_for(combination)), detail
  end

  private

  # A blocked miss budget or an open breaker answers without a send.
  # Action#rate_limited? can write the 24h block, so this reads the adapter.
  def assert_can_send
    if EngineClient::Breaker.current.open?
      flunk "The engine breaker is open. This test needs one successful miss send."
    end

    sends = miss_sends
    cap = Pricing::Settings.current.miss_pause_cap
    return unless miss_blocked? || sends >= cap

    flunk "Miss Pause cannot take another send (#{sends} recorded, cap #{cap})."
  end

  def miss_sends
    action = EngineClient::MissRateLimiter.current
    Pause.adapter.key_history(action.scope, action.identifier).sum(&:count)
  end

  def miss_blocked?
    action = EngineClient::MissRateLimiter.current
    Pause.adapter.rate_limited?(action.scope, action.identifier)
  end

  def request_together
    uri = pricing_uri
    threads = Array.new(CONCURRENCY) do
      Thread.new do
        Net::HTTP.start(uri.host, uri.port, open_timeout: 2, read_timeout: 15) do |http|
          http.get(uri.request_uri)
        end
      end
    end
    threads.map(&:value)
  end

  def pricing_uri
    URI::HTTP.build(
      host: "127.0.0.1",
      port: Integer(ENV.fetch("PORT", "3000")),
      path: "/api/v1/pricing",
      query: URI.encode_www_form(period: PERIOD, hotel: HOTEL, room: ROOM)
    )
  end

  def stored_calculations(combination)
    ActiveRecord::Base.uncached do
      Calculation.where(combination_id: combination.id).order(:id).to_a
    end
  end

  def report(responses, rows, sends_before, sends_after)
    statuses = responses.group_by(&:code).transform_values(&:count)
    bodies = responses.map { |response| compact_body(response) }.uniq
    [
      "miss sends #{sends_before} -> #{sends_after}",
      "calculations=#{rows.size} rates=#{rows.map(&:rate).join(",")}",
      "statuses=#{statuses}",
      *bodies
    ].join("\n")
  end

  def compact_body(response)
    "HTTP #{response.code} #{response.body.to_s.gsub(/[[:space:]]/, "")[0, 180]}"
  end

  def redis
    Rails.application.config.x.redis
  end
end
