module Pricing
  # Knobs read once at boot. Caps and the refresh interval are the ones
  # expected to move; the rest live here so a later change is the same edit.
  class Settings
    BUDGET_LIMIT = 1_000

    KEYS = {
      cron_pause_cap: ["CRON_PAUSE_CAP", 800],
      miss_pause_cap: ["MISS_PAUSE_CAP", 200],
      refresh_interval_minutes: ["REFRESH_INTERVAL_MINUTES", 4],
      relevancy_minutes: ["RELEVANCY_MINUTES", 30],
      sync_timeout_seconds: ["SYNC_TIMEOUT_SECONDS", 2],
      cron_timeout_seconds: ["CRON_TIMEOUT_SECONDS", 10],
      breaker_threshold: ["BREAKER_THRESHOLD", 5],
      breaker_cool_off_minutes: ["BREAKER_COOL_OFF_MINUTES", 5],
      batch_size: ["BATCH_SIZE", 36],
      retries_per_batch: ["RETRIES_PER_BATCH", 1]
    }.freeze

    class Invalid < StandardError; end

    attr_reader(*KEYS.keys)

    def self.load(env = ENV)
      values = KEYS.to_h do |name, (key, default)|
        [name, read_integer(env, key, default)]
      end

      settings = new(**values)
      settings.validate!
      settings.freeze
    end

    def self.current
      Rails.application.config.x.pricing
    end

    def self.read_integer(env, key, default)
      raw = env[key]
      return default if raw.nil? || raw.to_s.strip.empty?

      Integer(raw.to_s.strip, 10)
    end
    private_class_method :read_integer

    def initialize(**values)
      values.each do |name, value|
        instance_variable_set(:"@#{name}", value)
      end
    end

    def validate!
      sum = cron_pause_cap + miss_pause_cap
      return if sum <= BUDGET_LIMIT

      raise Invalid, "CRON_PAUSE_CAP and MISS_PAUSE_CAP sum to #{sum}, which is over #{BUDGET_LIMIT}"
    end
  end
end
