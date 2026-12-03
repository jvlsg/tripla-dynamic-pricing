# 01: Boot configuration, Postgres, and Redis

**What to build:** The Service boots against Postgres, with Redis up for coordination. Redis persistence is on, so a restart keeps today's Engine-request spend. The web process is the one that scales with traffic. The Engine container stays beside the Service.

Configuration is read once at boot from the environment. Defaults: cron Pause cap 800 sends / 24h, miss Pause cap 200 sends / 24h, refresh interval 240 seconds, relevancy 30 minutes, sync timeout 2 seconds, cron timeout 10 seconds, breaker threshold 5 consecutive failures, breaker cool-off 5 minutes, batch size 36. The caps and the interval are the knobs expected to move. The others live in the same configuration so a later change is the same kind of edit. An environment value overrides the default. The process refuses to boot when the two caps sum to more than 1,000. Timestamps the Service records are UTC. The test database stays SQLite.

**Blocked by:** None (can start immediately)

**Status:** resolved

- [x] With the documented defaults, the Service boots and uses Postgres and Redis.
- [x] Setting a knob in the environment changes the value the Service runs with.
- [x] Redis persistence is on, so a restart keeps the keys that record today's Engine-request spend.
- [x] The process refuses to boot when the cron cap and the miss cap sum past 1,000.
- [x] The test database remains SQLite.
- [x] Timestamps the Service records are UTC.

## Comments

Configuration is `Pricing::Settings`, read once in `config/initializers/pricing.rb`. Development and production use Postgres; the suite forces `RAILS_ENV=test` and SQLite. Redis AOF is on, with the data directory on a volume. Boot checks Postgres and Redis outside the suite, and refuses to start when the two pause caps sum to more than 1000.
