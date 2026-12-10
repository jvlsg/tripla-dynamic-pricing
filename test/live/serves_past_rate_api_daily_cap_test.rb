# 10_000 GETs of random catalog combinations, with a concurrent spike larger
# than one batch and three sweeps claimed by interview-cron. Passes when more
# than 1_000 return 200 and this run records at most 1_000 Engine POSTs.
# The default live-test run executes this file last.
#
#   docker compose exec -T interview-dev ./bin/live-test
#   docker compose exec -T interview-dev ./bin/live-test test/live/serves_past_rate_api_daily_cap_test.rb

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

class ServesPastRateApiDailyCapTest < Minitest::Test
  ATTEMPTS = 10_000
  SERVED_FLOOR = 1_000
  MINIMUM_SPIKE = 36
  CHUNK_SIZE = 5

  RequestError = Struct.new(:error) do
    def code
      nil
    end
  end

  SweepResult = Struct.new(:id, :finished_at, :error)

  def test_serves_past_the_engine_daily_cap
    Combination::Catalog.seed!
    assert_can_sweep
    snapshot = last_queried_snapshot
    sends_before = engine_sends
    assert_server_up

    # Cold catalog: no stored rate, and nothing is relevant until a GET stamps it.
    Calculation.delete_all
    Combination.update_all(last_queried_at: nil)

    width = spike_width
    remaining = ATTEMPTS - width
    first_half = remaining / 2
    sweeps = []
    responses = []

    sweeps << enqueue_and_wait
    responses.concat(request_spike(width))
    sweeps << enqueue_and_wait
    responses.concat(fetch_many(first_half))
    sweeps << enqueue_and_wait
    responses.concat(fetch_many(remaining - first_half))

    sends_after = engine_sends
    detail = report(responses, sends_before, sends_after, sweeps)

    assert_equal ATTEMPTS, responses.size, detail
    assert served(responses) > SERVED_FLOOR, detail
    assert engine_delta(sends_before, sends_after) <= Pricing::Settings::BUDGET_LIMIT, detail
  ensure
    restore_last_queried_at(snapshot)
  end

  private

  # One more concurrent GET than a batch, and at least 37.
  def spike_width
    [MINIMUM_SPIKE, Pricing::Settings.current.batch_size].max + 1
  end

  # An open breaker or a spent cron budget finishes the sweep without a send.
  # Action#rate_limited? can write the 24h block, so this reads the adapter.
  def assert_can_sweep
    if EngineClient::Breaker.current.open?
      flunk "The engine breaker is open. The sweep would send nothing."
    end

    sends = cron_sends
    cap = Pricing::Settings.current.cron_pause_cap
    return unless cron_blocked? || sends >= cap

    flunk "Cron Pause cannot take another send (#{sends} recorded, cap #{cap})."
  end

  # A refused connection flunks here, before the 10_000 GETs.
  def assert_server_up
    response = request_pricing(**catalog_rows.first)
    return unless response.is_a?(RequestError)

    error = response.error
    flunk "pricing server is not accepting connections on port #{port}: #{error.class}: #{error.message}"
  end

  def last_queried_snapshot
    Combination.order(:id).pluck(:id, :last_queried_at).to_h
  end

  def restore_last_queried_at(snapshot)
    return if snapshot.nil?

    snapshot.each do |id, last_queried_at|
      Combination.where(id: id).update_all(last_queried_at: last_queried_at)
    end
  end

  def enqueue_and_wait
    record = enqueue_sweep
    wait_for_cron(record)
    failure = SolidQueue::FailedExecution.find_by(job_id: record.id)
    error_line = failure.error.to_s.lines.first&.strip if failure
    SweepResult.new(record.id, record.finished_at, error_line)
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

  def request_spike(width)
    queries = Array.new(width) { catalog_rows.sample }
    threads = queries.map do |query|
      Thread.new { request_pricing(**query) }
    end
    threads.map(&:value)
  end

  def fetch_many(count)
    queue = Queue.new
    count.times { queue << catalog_rows.sample }
    workers = [CHUNK_SIZE, count].min
    threads = Array.new(workers) { Thread.new { drain(queue) } }
    threads.flat_map(&:value)
  end

  def drain(queue)
    results = []
    http = nil
    while (query = pop_query(queue))
      begin
        http ||= open_http
        result = request_with(http, **query)
      rescue StandardError => error
        close_http(http)
        http = nil
        results << RequestError.new(error)
        next
      end

      if result.is_a?(RequestError)
        close_http(http)
        http = nil
      end
      results << result
    end
    results
  ensure
    close_http(http)
  end

  def open_http
    Net::HTTP.start("127.0.0.1", port, open_timeout: 2, read_timeout: 15)
  end

  def close_http(http)
    http&.finish
  rescue StandardError
    nil
  end

  def pop_query(queue)
    queue.pop(true)
  rescue ThreadError
    nil
  end

  def request_pricing(period:, hotel:, room:)
    uri = pricing_uri(period:, hotel:, room:)
    Net::HTTP.start(uri.host, uri.port, open_timeout: 2, read_timeout: 15) do |http|
      http.get(uri.request_uri)
    end
  rescue StandardError => error
    RequestError.new(error)
  end

  def request_with(http, period:, hotel:, room:)
    uri = pricing_uri(period:, hotel:, room:)
    http.get(uri.request_uri)
  rescue StandardError => error
    RequestError.new(error)
  end

  def pricing_uri(period:, hotel:, room:)
    URI::HTTP.build(
      host: "127.0.0.1",
      port: port,
      path: "/api/v1/pricing",
      query: URI.encode_www_form(period:, hotel:, room:)
    )
  end

  def port
    Integer(ENV.fetch("PORT", "3000"))
  end

  def catalog_rows
    @catalog_rows ||= Combination.order(:id).pluck(:period, :hotel, :room).map do |period, hotel, room|
      { period:, hotel:, room: }
    end
  end

  def engine_sends
    [miss_sends, cron_sends]
  end

  def engine_delta(before, after)
    after.sum - before.sum
  end

  def miss_sends
    action = EngineClient::MissRateLimiter.current
    Pause.adapter.key_history(action.scope, action.identifier).sum(&:count)
  end

  def cron_sends
    action = EngineClient::CronRateLimiter.current
    Pause.adapter.key_history(action.scope, action.identifier).sum(&:count)
  end

  def cron_blocked?
    action = EngineClient::CronRateLimiter.current
    Pause.adapter.rate_limited?(action.scope, action.identifier)
  end

  def served(responses)
    responses.count { |response| response.code.to_i == 200 }
  end

  def report(responses, sends_before, sends_after, sweeps)
    statuses = responses.group_by { |response| status_key(response) }.transform_values(&:count)
    miss_before, cron_before = sends_before
    miss_after, cron_after = sends_after
    [
      "served #{served(responses)} of #{responses.size} (floor #{SERVED_FLOOR})",
      "miss sends #{miss_before} -> #{miss_after}",
      "cron sends #{cron_before} -> #{cron_after}",
      "engine sends #{engine_delta(sends_before, sends_after)} (cap #{Pricing::Settings::BUDGET_LIMIT})",
      "statuses=#{statuses}",
      *sweeps.each_with_index.map { |sweep, index| sweep_line(index + 1, sweep) }
    ].join("\n")
  end

  def status_key(response)
    code = response.code
    return code.to_s if code

    response.error.class.name
  end

  def sweep_line(index, sweep)
    line = "sweep #{index} solid_queue_job=#{sweep.id} finished_at=#{sweep.finished_at}"
    return line if sweep.error.nil? || sweep.error.empty?

    "#{line} failed: #{sweep.error}"
  end
end
