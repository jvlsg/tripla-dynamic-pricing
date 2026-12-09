require "test_helper"

class EngineClientTest < ActiveSupport::TestCase
  PRICING_URL = "http://rate-api.test/pricing"
  TOKEN = "test-token"
  SUMMER = { period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze
  AUTUMN = { period: "Autumn", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze
  WINTER = { period: "Winter", hotel: "GitawayHotel", room: "BooleanTwin" }.freeze

  test "the pricing post is not retried by the http client" do
    captured = nil
    basement = nil
    basement = HTTParty::Basement.method(:post)
    HTTParty::Basement.define_singleton_method(:post) do |path, options = {}, &block|
      captured = options
      basement.call(path, options, &block)
    end

    stub_rates(rate_entry(SUMMER, "15000"))
    result = miss_client.list_rates(SUMMER, timeout_seconds: 2, request_id: "once")

    assert result.success?
    assert_equal 0, captured[:max_retries]
    assert_equal 2.0, captured[:timeout]
  ensure
    HTTParty::Basement.define_singleton_method(:post, basement) if basement
  end

  test "one combination and several combinations succeed as a list of integer rates" do
    stub_rates(rate_entry(SUMMER, "15000"))
    one = miss_client.list_rates(SUMMER, timeout_seconds: 2, request_id: "one")

    assert one.success?
    assert_equal [rate(SUMMER, 15_000)], one.value
    assert_instance_of Integer, one.value.first.rate

    stub_rates(rate_entry(SUMMER, "15000"), rate_entry(AUTUMN, 17_000))
    several = miss_client.list_rates([SUMMER, AUTUMN], timeout_seconds: 2, request_id: "many")

    assert several.success?
    assert_equal [rate(SUMMER, 15_000), rate(AUTUMN, 17_000)], several.value
    assert several.value.all? { |entry| entry.rate.is_a?(Integer) }

    assert_requested :post, PRICING_URL, times: 2
    assert_requested :post, PRICING_URL do |request|
      JSON.parse(request.body) == { "attributes" => [SUMMER.stringify_keys] } &&
        header(request, "token") == TOKEN &&
        header(request, "content-type") == "application/json"
    end
    assert_requested :post, PRICING_URL do |request|
      JSON.parse(request.body) == { "attributes" => [SUMMER.stringify_keys, AUTUMN.stringify_keys] }
    end
  end

  test "a shorter list of valid rates is a success" do
    stub_rates(rate_entry(SUMMER, "15000"))

    result = miss_client.list_rates([SUMMER, AUTUMN], timeout_seconds: 2, request_id: "short")

    assert result.success?
    assert_equal [rate(SUMMER, 15_000)], result.value
  end

  test "an unusable body is engine_error for the whole call" do
    payloads = [
      [rate_entry(SUMMER, 15.5)],
      [rate_entry(SUMMER, "")],
      [rate_entry(SUMMER, "15000abc")],
      [rate_entry(SUMMER, "15000 ")],
      [rate_entry(SUMMER, " ")],
      [SUMMER.stringify_keys],
      [],
      [rate_entry(SUMMER, "15000"), rate_entry(AUTUMN, 15.0)]
    ]

    payloads.each do |rates|
      WebMock.reset!
      WebMock.disable_net_connect!
      Rails.application.config.x.redis.flushdb
      stub_rates(*rates)

      result = miss_client.list_rates([SUMMER, AUTUMN], timeout_seconds: 2, request_id: "bad")

      assert result.failure?, rates.inspect
      assert_equal(
        [EngineErrors::INTERNAL_ERROR.code, EngineErrors::INTERNAL_ERROR.message, "bad"],
        [result.code, result.message, result.request_id]
      )
    end
  end

  test "one combination whose rate names a different triple is engine_error" do
    stub_rates(rate_entry(AUTUMN, "15000"))

    result = miss_client.list_rates(SUMMER, timeout_seconds: 2, request_id: "other")

    assert_equal(
      [EngineErrors::INTERNAL_ERROR.code, EngineErrors::INTERNAL_ERROR.message, "other"],
      [result.code, result.message, result.request_id]
    )
  end

  test "an open breaker posts nothing and does not spend the budget" do
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    cool_off = Pricing::Settings.current.breaker_cool_off_minutes.minutes

    with_rate_limit(CalculationMissRateLimiter, 1) do
      travel_to(now) do
        force_open_engine_breaker
        result = miss_client.list_rates(SUMMER, timeout_seconds: 2, request_id: "open")

        assert_equal(
          [EngineErrors::UNAVAILABLE.code, EngineErrors::UNAVAILABLE.message, "open"],
          [result.code, result.message, result.request_id]
        )
        assert_not_requested :post, PRICING_URL
      end

      travel_to(now + cool_off + 1.second) do
        stub_rates(rate_entry(SUMMER, "15000"))
        result = miss_client.list_rates(SUMMER, timeout_seconds: 2, request_id: "later")

        assert result.success?
        assert_equal 15_000, result.value.first.rate
      end
    end

    assert_requested :post, PRICING_URL, times: 1
  end

  test "a breaker that opens as the send starts posts nothing and does not spend the budget" do
    now = Time.utc(2026, 11, 29, 9, 0, 0)
    cool_off = Pricing::Settings.current.breaker_cool_off_minutes.minutes
    limiter = CalculationMissRateLimiter.current
    original = limiter.method(:rate_limited?)
    tripped = false
    limiter.define_singleton_method(:rate_limited?) do
      limited = original.call
      unless tripped
        tripped = true
        light = Stoplight(EngineBreaker::NAME)
        Pricing::Settings.current.breaker_threshold.times do
          light.run { raise "failed send" }
        rescue StandardError
          nil
        end
      end
      limited
    end
    client = build_client(limiter)

    with_rate_limit(CalculationMissRateLimiter, 1) do
      travel_to(now) do
        result = client.list_rates(SUMMER, timeout_seconds: 2, request_id: "race")

        assert EngineBreaker.current.open?
        assert_equal EngineErrors::UNAVAILABLE.code, result.code
        assert_equal EngineErrors::UNAVAILABLE.message, result.message
        assert_not_requested :post, PRICING_URL
      end

      travel_to(now + cool_off + 1.second) do
        stub_rates(rate_entry(SUMMER, "15000"))
        assert build_client(CalculationMissRateLimiter.current).list_rates(SUMMER, timeout_seconds: 2).success?
      end
    end

    assert_requested :post, PRICING_URL, times: 1
  end

  test "a spent rate limiter budget is budget_spent and posts nothing" do
    with_rate_limit(CalculationMissRateLimiter, 1) do
      stub_rates(rate_entry(SUMMER, "15000"))
      assert miss_client.list_rates(SUMMER, timeout_seconds: 2, request_id: "first").success?

      refused = miss_client.list_rates(AUTUMN, timeout_seconds: 2, request_id: "second")

      assert_equal(
        [EngineErrors::BUDGET_SPENT.code, EngineErrors::BUDGET_SPENT.message, "second"],
        [refused.code, refused.message, refused.request_id]
      )
      assert_requested :post, PRICING_URL, times: 1
    end
  end

  test "a timeout or an error response still counts and a refused send does not" do
    with_rate_limit(CalculationMissRateLimiter, 1) do
      stub_request(:post, PRICING_URL).to_timeout
      timed_out = miss_client.list_rates(SUMMER, timeout_seconds: 2, request_id: "slow")

      assert_equal(
        [EngineErrors::TIMEOUT.code, EngineErrors::TIMEOUT.message, "slow"],
        [timed_out.code, timed_out.message, timed_out.request_id]
      )
      assert_equal EngineErrors::BUDGET_SPENT.code, miss_client.list_rates(AUTUMN, timeout_seconds: 2).code
      assert_requested :post, PRICING_URL, times: 1
    end

    Rails.application.config.x.redis.flushdb

    with_rate_limit(CalculationMissRateLimiter, 1) do
      stub_request(:post, PRICING_URL).to_return(status: 502, body: "no", headers: json_headers)
      errored = miss_client.list_rates(SUMMER, timeout_seconds: 2, request_id: "down")

      assert_equal(
        [EngineErrors::INTERNAL_ERROR.code, EngineErrors::INTERNAL_ERROR.message, "down"],
        [errored.code, errored.message, errored.request_id]
      )
      assert_equal EngineErrors::BUDGET_SPENT.code, miss_client.list_rates(AUTUMN, timeout_seconds: 2).code
    end
  end

  test "a blocked miss budget stays blocked for 24 hours and does not trickle back" do
    with_rate_limit(CalculationMissRateLimiter, 2) do
      stub_request(:post, PRICING_URL).to_timeout
      start = Time.utc(2026, 11, 29, 9, 0, 0)

      travel_to(start) do
        assert_equal EngineErrors::TIMEOUT.code, miss_client.list_rates(SUMMER, timeout_seconds: 2).code
      end

      near_end = start + 86_390.seconds
      travel_to(near_end) do
        assert_equal EngineErrors::TIMEOUT.code, miss_client.list_rates(SUMMER, timeout_seconds: 2).code
        assert_equal EngineErrors::BUDGET_SPENT.code, miss_client.list_rates(AUTUMN, timeout_seconds: 2).code
      end
      assert_requested :post, PRICING_URL, times: 2

      travel_to(start + 86_401.seconds) do
        assert_equal EngineErrors::BUDGET_SPENT.code, miss_client.list_rates(WINTER, timeout_seconds: 2).code
      end
      assert_requested :post, PRICING_URL, times: 2

      travel_to(near_end + 24.hours + 1.second) do
        assert_equal EngineErrors::TIMEOUT.code, miss_client.list_rates(WINTER, timeout_seconds: 2).code
      end
      assert_requested :post, PRICING_URL, times: 3
    end
  end

  test "timeouts and engine errors from either client share the engine breaker and a success clears it" do
    threshold = Pricing::Settings.current.breaker_threshold
    cool_off = Pricing::Settings.current.breaker_cool_off_minutes.minutes
    start = Time.utc(2026, 11, 29, 9, 0, 0)
    miss = miss_client
    sweep = sweep_client

    stub_request(:post, PRICING_URL)
      .to_raise(Timeout::Error).times(threshold - 1).then
      .to_return(ok_body([rate_entry(AUTUMN, "15000")])).then
      .to_return(status: 500, body: "no", headers: json_headers).times(threshold - 1).then
      .to_raise(Errno::ECONNREFUSED).then
      .to_timeout

    travel_to(start) do
      (threshold - 1).times do |i|
        assert_equal EngineErrors::TIMEOUT.code, miss.list_rates(SUMMER, timeout_seconds: 2, request_id: "m-#{i}").code
      end

      cleared = sweep.list_rates(AUTUMN, timeout_seconds: 10, request_id: nil)
      assert cleared.success?
      refute EngineBreaker.current.open?
    end

    opened_at = start + 1.minute
    travel_to(opened_at) do
      (threshold - 1).times do |i|
        assert_equal EngineErrors::INTERNAL_ERROR.code, sweep.list_rates(SUMMER, timeout_seconds: 10, request_id: nil).code
      end

      opening = miss.list_rates(SUMMER, timeout_seconds: 2, request_id: "open")
      assert_equal EngineErrors::INTERNAL_ERROR.code, opening.code
      assert EngineBreaker.current.open?

      refused = sweep.list_rates(WINTER, timeout_seconds: 10, request_id: nil)
      assert_equal EngineErrors::UNAVAILABLE.code, refused.code
    end

    assert_requested :post, PRICING_URL, times: threshold * 2

    travel_to(opened_at + cool_off) do
      assert_equal EngineErrors::UNAVAILABLE.code, miss.list_rates(WINTER, timeout_seconds: 2).code
    end
    assert_requested :post, PRICING_URL, times: threshold * 2

    travel_to(opened_at + cool_off + 1.second) do
      assert_equal EngineErrors::TIMEOUT.code, miss.list_rates(WINTER, timeout_seconds: 2).code
    end
    assert_requested :post, PRICING_URL, times: (threshold * 2) + 1
  end

  private

  def miss_client
    build_client(CalculationMissRateLimiter.current)
  end

  def sweep_client
    build_client(CalculationCronRateLimiter.current)
  end

  def build_client(rate_limiter)
    EngineClient.new(
      base_url: "http://rate-api.test",
      token: TOKEN,
      rate_limiter: rate_limiter
    )
  end

  def stub_rates(*entries)
    stub_request(:post, PRICING_URL).to_return(ok_body(entries))
  end

  def ok_body(entries)
    { status: 200, body: { rates: entries }.to_json, headers: json_headers }
  end

  def json_headers
    { "Content-Type" => "application/json" }
  end

  def rate_entry(triple, amount)
    triple.merge(rate: amount).stringify_keys
  end

  def header(request, name)
    request.headers.each do |key, value|
      return value if key.to_s.downcase == name
    end
    nil
  end

  def rate(triple, amount)
    EngineClient::Rate.new(period: triple[:period], hotel: triple[:hotel], room: triple[:room], rate: amount)
  end
end
