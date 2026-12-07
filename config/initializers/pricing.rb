# Loads the Service settings and verifies the Redis and Postgres connections.
# Pause is one configuration for every Engine-request budget. The miss action
# and the later cron action are two scopes, not two configurations.
require Rails.root.join("config/pricing/settings")
require Rails.root.join("config/pricing/connection_verifier")

Rails.application.config.x.pricing = Pricing::Settings.load(ENV)

redis_url = Pricing::ConnectionVerifier.redis_url_for(Rails.env)
redis = Redis.new(url: redis_url)
Pricing::ConnectionVerifier.verify!(redis: redis, database: ActiveRecord::Base, check: !Rails.env.test?)
Rails.application.config.x.redis_url = redis_url
Rails.application.config.x.redis = redis

# One circuit breaker in this Redis, shared by every workload that calls the Engine.
# Stoplight compares cool-off to Time.now, so it follows the application clock.
# The test clock is moved with travel_to, which is not Redis time, so the
# skew warning stays off there.
settings = Rails.application.config.x.pricing
Stoplight.configure do |config|
  config.data_store = Stoplight::DataStore::Redis.new(redis, warn_on_clock_skew: !Rails.env.test?)
  config.threshold = settings.breaker_threshold
  config.cool_off_time = settings.breaker_cool_off_minutes * 60
  config.traffic_control = :consecutive_errors
  config.notifiers = [Stoplight::Notifier::Logger.new(Rails.logger)]
end

pause_redis = URI.parse(redis_url)
Pause.configure do |config|
  config.redis_host = pause_redis.host
  config.redis_port = pause_redis.port || 6379
  config.redis_db = pause_redis.path.to_s.delete_prefix("/").presence || "0"
  # One-second buckets, kept for the same 24h the miss action measures.
  # The block itself is a timestamp compared to the application clock,
  # so travel_to ends it without sleeping.
  config.resolution = 1
  config.history = 86_400
end
