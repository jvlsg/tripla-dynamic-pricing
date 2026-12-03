# Loads the Service settings and verifies the Redis and Postgres connections.
require Rails.root.join("config/pricing/settings")
require Rails.root.join("config/pricing/connection_verifier")

Rails.application.config.x.pricing = Pricing::Settings.load(ENV)

redis_url = Pricing::ConnectionVerifier.redis_url_for(Rails.env)
redis = Redis.new(url: redis_url)
Pricing::ConnectionVerifier.verify!(redis: redis, database: ActiveRecord::Base, check: !Rails.env.test?)
Rails.application.config.x.redis_url = redis_url
Rails.application.config.x.redis = redis
