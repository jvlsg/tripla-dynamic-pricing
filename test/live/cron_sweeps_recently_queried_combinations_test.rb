# interview-cron claims an enqueued SweepCombinationsJob. Recently queried
# Combinations spend one cron send, and a failed attempt is retried once. A
# Combination with no last_queried_at gains no Calculation.
# This does not wait for the recurring tick.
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

class CronSweepsRecentlyQueriedCombinationsTest < Minitest::Test
  HOT = [
    { period: "Summer", hotel: "GitawayHotel", room: "SingletonRoom" },
    { period: "Autumn", hotel: "GitawayHotel", room: "SingletonRoom" },
    { period: "Winter", hotel: "GitawayHotel", room: "BooleanTwin" }
  ].freeze
  COLD = { period: "Spring", hotel: "RecursionRetreat", room: "RestfulKing" }.freeze

  def test_cron_container_sweeps_recently_queried_combinations
    Combination::Catalog.seed!
    assert_can_send

    Combination.update_all(last_queried_at: nil)
    hot = HOT.map { |attrs| Combination.find_by!(**attrs) }
    cold = Combination.find_by!(**COLD)
    hot.each { |combination| combination.update!(last_queried_at: Time.current) }
    cold_before = calculation_count(cold)

    sends_before = cron_sends
    record = enqueue_sweep
    wait_for_cron(record)
    sends_after = cron_sends
    failure = SolidQueue::FailedExecution.find_by(job_id: record.id)
    detail = report(record, sends_before, sends_after, failure)

    flunk "sweep failed: #{failure.error.to_s.lines.first}\n#{detail}" if failure

    attempts = Pricing::Settings.current.retries_per_batch + 1
    delta = sends_after - sends_before
    assert (1..attempts).cover?(delta), detail
    assert_equal cold_before, calculation_count(cold), detail
  ensure
    hot&.each { |combination| combination.update!(last_queried_at: nil) }
  end

  private

  # An open breaker or a spent cron budget finishes the job without a send.
  # Action#rate_limited? can write the 24h block, so this reads the adapter.
  def assert_can_send
    if EngineClient::Breaker.current.open?
      flunk "The engine breaker is open. The sweep would send nothing."
    end

    sends = cron_sends
    cap = Pricing::Settings.current.cron_pause_cap
    return unless cron_blocked? || sends >= cap

    flunk "Cron Pause cannot take another send (#{sends} recorded, cap #{cap})."
  end

  def enqueue_sweep
    enqueued = SweepCombinationsJob.perform_later
    if enqueued.provider_job_id
      SolidQueue::Job.find(enqueued.provider_job_id)
    else
      SolidQueue::Job.find_by!(active_job_id: enqueued.job_id)
    end
  end

  def wait_for_cron(record)
    deadline = Time.current + wait_seconds
    until record.reload.finished_at
      next sleep 0.2 if Time.current < deadline

      flunk "interview-cron did not finish SolidQueue job #{record.id}"
    end
  end

  # One try, plus one retry. Each try can sit for the cron timeout.
  def wait_seconds
    settings = Pricing::Settings.current
    attempts = settings.retries_per_batch + 1
    settings.cron_timeout_seconds * attempts + 5
  end

  def cron_sends
    action = EngineClient::CronRateLimiter.current
    Pause.adapter.key_history(action.scope, action.identifier).sum(&:count)
  end

  def cron_blocked?
    action = EngineClient::CronRateLimiter.current
    Pause.adapter.rate_limited?(action.scope, action.identifier)
  end

  def calculation_count(combination)
    ActiveRecord::Base.uncached { combination.calculations.count }
  end

  def report(record, sends_before, sends_after, failure)
    [
      "solid_queue_job=#{record.id} finished_at=#{record.finished_at}",
      "cron sends #{sends_before} -> #{sends_after}",
      ("failed: #{failure.error.to_s.lines.first}" if failure)
    ].compact.join("\n")
  end
end
