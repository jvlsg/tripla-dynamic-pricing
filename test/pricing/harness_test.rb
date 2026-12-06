require "test_helper"

class Pricing::HarnessTest < ActiveSupport::TestCase
  test "test setup flushes the test redis index" do
    redis = Rails.application.config.x.redis
    service_index = Pricing::ConnectionVerifier.redis_url_for("development")

    assert_equal Pricing::ConnectionVerifier.redis_url_for("test"), Rails.application.config.x.redis_url
    refute_equal service_index, Rails.application.config.x.redis_url

    redis.set("pricing:harness", "present")
    run_callbacks(:setup)
    assert_nil redis.get("pricing:harness")
    assert_equal "PONG", redis.ping
  end

  test "the suite runs as one worker" do
    assert_equal 1, Minitest.parallel_executor.size
  end

  test "webmock is the http interceptor and the only test-only dependency" do
    test_group = File.read(Rails.root.join("Gemfile"))[/^group :test do\n(.*?)^end/m, 1]
    gems = test_group.scan(/^\s*gem\s+["']([^"']+)["']/).flatten

    assert_equal ["webmock"], gems
    refute WebMock.net_connect_allowed?

    stub_request(:post, "http://rate-api.test/pricing").to_return(status: 200, body: '{"rates":[]}')
    response = HTTParty.post("http://rate-api.test/pricing", body: { attributes: [] }.to_json)

    assert_equal 200, response.code
    assert_requested :post, "http://rate-api.test/pricing", times: 1
    assert_raises(WebMock::NetConnectNotAllowedError) do
      HTTParty.post("http://rate-api.test/live")
    end
  end
end
