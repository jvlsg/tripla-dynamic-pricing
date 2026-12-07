require "test_helper"
require "open3"

class Pricing::BootTest < ActiveSupport::TestCase
  test "timestamps are UTC" do
    assert_equal ["UTC", :utc], [Time.zone.name, ActiveRecord.default_timezone]
  end

  test "the service is configured for postgres and the suite stays on sqlite" do
    configs = YAML.safe_load(
      ERB.new(File.read(Rails.root.join("config/database.yml"))).result,
      aliases: true
    )

    assert_equal "postgresql", configs.dig("development", "adapter")
    assert_equal "postgresql", configs.dig("production", "adapter")
    assert_equal ["sqlite3", "storage/test.sqlite3"], configs.fetch("test").values_at("adapter", "database")
    assert_equal "SQLite", ActiveRecord::Base.connection.adapter_name
  end

  test "redis persists and the web process points at postgres and redis" do
    services = YAML.safe_load_file(Rails.root.join("docker-compose.yml")).fetch("services")
    redis = services.fetch("redis")

    assert_match(/--appendonly\s+yes\b/, redis.fetch("command").join(" "))
    assert redis.fetch("volumes").any? { |entry| entry.end_with?(":/data") }
    assert services.key?("postgres")
    assert services.key?("rate-api")
    assert_equal(
      {
        "DATABASE_URL" => "postgres://postgres:postgres@postgres:5432/dynamic_pricing_development",
        "REDIS_URL" => "redis://redis:6379/0",
        "TEST_REDIS_URL" => "redis://redis:6379/1"
      },
      services.fetch("interview-dev").fetch("environment").slice("DATABASE_URL", "REDIS_URL", "TEST_REDIS_URL")
    )
  end

  test "compose runs one migrate process, a web server, and a separate cron jobs process" do
    services = YAML.safe_load_file(Rails.root.join("docker-compose.yml")).fetch("services")

    assert_equal ["./bin/rails", "db:prepare"], services.fetch("migrate").fetch("command")
    assert_equal ["./bin/rails", "server", "-b", "0.0.0.0"], services.fetch("interview-dev").fetch("command")
    assert_equal ["./bin/jobs"], services.fetch("interview-cron").fetch("command")
    assert_equal(
      { "migrate" => { "condition" => "service_completed_successfully" } },
      services.fetch("interview-dev").fetch("depends_on").slice("migrate")
    )
    assert_equal(
      { "migrate" => { "condition" => "service_completed_successfully" } },
      services.fetch("interview-cron").fetch("depends_on").slice("migrate")
    )
  end


  test "test redis is a different index from the service" do
    {
      ["test", {}] => "redis://localhost:6379/1",
      ["development", {}] => "redis://localhost:6379/0",
      ["test", { "TEST_REDIS_URL" => "redis://redis:6379/1" }] => "redis://redis:6379/1",
      ["production", { "REDIS_URL" => "redis://redis:6379/0" }] => "redis://redis:6379/0"
    }.each do |(env, environ), url|
      assert_equal url, Pricing::ConnectionVerifier.redis_url_for(env, environ)
    end

    assert_equal Pricing::ConnectionVerifier.redis_url_for("test"), Rails.application.config.x.redis_url
    assert_instance_of Redis, Rails.application.config.x.redis
  end

  test "a non-test boot verifies postgres and redis" do
    database, redis = doubles

    Pricing::ConnectionVerifier.verify!(redis: redis, database: database, check: true)

    assert database.verified
    assert_equal 1, redis.pings
  end

  test "the suite does not ping redis or open a service connection" do
    database, redis = doubles("down")

    Pricing::ConnectionVerifier.verify!(redis: redis, database: database, check: false)

    assert_nil database.verified
    assert_equal 0, redis.pings
  end

  test "a failed redis ping refuses boot" do
    database, redis = doubles("NO")

    assert_raises(Pricing::Settings::Invalid) do
      Pricing::ConnectionVerifier.verify!(redis: redis, database: database, check: true)
    end
  end

  test "setting a knob in the environment changes the value the process runs with" do
    stdout, stderr, status = rails_runner(
      { "REFRESH_INTERVAL_SECONDS" => "120" },
      "print Rails.application.config.x.pricing.refresh_interval_seconds"
    )

    assert status.success?, stderr
    assert_equal "120", stdout.strip
  end

  test "the suite stays on sqlite when DATABASE_URL points at postgres" do
    stdout, stderr, status = rails_runner(
      { "DATABASE_URL" => "postgres://postgres:postgres@postgres:5432/dynamic_pricing_development" },
      "print ActiveRecord::Base.connection.adapter_name"
    )

    assert status.success?, stderr
    assert_equal "SQLite", stdout.strip
  end

  private

  def rails_runner(env, code)
    Open3.capture3(env, "bin/rails", "runner", code, chdir: Rails.root.to_s)
  end

  def doubles(response = "PONG")
    [DatabaseDouble.new, RedisDouble.new(response)]
  end

  class DatabaseDouble
    attr_reader :verified

    def connection = self

    def verify!
      @verified = true
    end
  end

  class RedisDouble
    attr_reader :pings

    def initialize(response)
      @response = response
      @pings = 0
    end

    def ping
      @pings += 1
      @response
    end
  end
end
