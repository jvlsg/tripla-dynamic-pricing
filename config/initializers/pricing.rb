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
