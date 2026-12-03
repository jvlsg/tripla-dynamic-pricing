module Pricing
  # Confirms Postgres and Redis answer before the process serves. The suite
  # skips that check so tests boot without those containers; the Service does not.
  class ConnectionVerifier
    def self.redis_url_for(env, environ = ENV)
      if env == "test"
        environ.fetch("TEST_REDIS_URL", "redis://localhost:6379/1")
      else
        environ.fetch("REDIS_URL", "redis://localhost:6379/0")
      end
    end

    def self.verify!(redis:, database:, check:)
      return redis unless check

      database.connection.verify!
      response = redis.ping
      return redis if response == "PONG"

      raise Settings::Invalid, "Redis did not respond to PING (got #{response.inspect})"
    end
  end
end
