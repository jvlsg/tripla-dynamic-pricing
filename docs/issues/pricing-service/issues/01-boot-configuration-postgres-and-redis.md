# 01: Boot configuration, Postgres, and Redis

**What to build:** The Service boots against Postgres, with Redis up for coordination. Redis persistence is on, so a restart keeps today's Engine-request spend. The web process is the one that scales with traffic. The Engine container stays beside the Service.

Configuration is read once at boot from the environment. Defaults: cron Pause cap 800 sends / 24h, miss Pause cap 200 sends / 24h, refresh interval 240 seconds, relevancy 30 minutes, sync timeout 2 seconds, cron timeout 10 seconds, breaker threshold 5 consecutive failures, breaker cool-off 5 minutes, batch size 36. The caps and the interval are the knobs expected to move. The others live in the same configuration so a later change is the same kind of edit. An environment value overrides the default. The process refuses to boot when the two caps sum to more than 1,000. Timestamps the Service records are UTC. The test database stays SQLite.

**Blocked by:** None (can start immediately)

**Status:** ready-for-agent

- [ ] With the documented defaults, the Service boots and uses Postgres and Redis.
- [ ] Setting a knob in the environment changes the value the Service runs with.
- [ ] Redis persistence is on, so a restart keeps the keys that record today's Engine-request spend.
- [ ] The process refuses to boot when the cron cap and the miss cap sum past 1,000.
- [ ] The test database remains SQLite.
- [ ] Timestamps the Service records are UTC.
