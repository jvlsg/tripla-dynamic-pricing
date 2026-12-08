# Local integration harness (scenarios A–F)

Quick-and-dirty bash pack for live compose validation. **Not** wired into `bin/rails test` or CI. João validates manually; scripts print `EXPECTED` / `OBSERVE` hints (soft compares, no hard CI assertions).

Scenarios **G/H are intentionally omitted**.

Plan reference: Project `docs/local-integration-testing-plan.md` §2 / §4 / §6.

## Prerequisites

- Docker Compose
- Host tools: `curl`, `jq`, and either GNU `parallel` or `xargs -P`
- **Supported bring-up:** `docker-compose.yml` **+** `docker-compose.local-fast.yml` (production Rails env + tiny pricing knobs)

Default `docker compose up` alone stays on `RAILS_ENV=development` for everyday coding. A–F expect the local-fast overlay.

## Bring-up (supported path for A–F)

```bash
# Production boot + local-fast pricing knobs (web + cron + migrate/seed)
docker compose -f docker-compose.yml -f docker-compose.local-fast.yml up -d --build

# Optional Postgres/Redis UIs (compose profile — not started by default)
docker compose -f docker-compose.yml -f docker-compose.local-fast.yml --profile observability up -d

# Smoke (HTTP — FORCE_SSL=false under local-fast)
curl -sS 'http://localhost:3000/api/v1/pricing?period=Summer&hotel=FloatingPointResort&room=SingletonRoom' | jq .
```

### Observability UIs (profile `observability`)

| UI | URL | Notes |
| --- | --- | --- |
| Adminer (Postgres) | http://localhost:8081 | System **PostgreSQL**, server **`postgres`**, user/password **`postgres` / `postgres`**, DB **`dynamic_pricing_development`** |
| Redis Commander | http://localhost:8082 | Pre-wired to compose Redis db `0` (`REDIS_HOSTS=local:redis:6379:0`) |

```bash
# UIs only (stack already up)
docker compose --profile observability up -d adminer redis-commander
```

### Production-mode boot caveats

`docker-compose.local-fast.yml` sets on **migrate**, **interview-dev**, and **interview-cron**:

| Knob | Value | Why |
| --- | --- | --- |
| `RAILS_ENV` / `RACK_ENV` | `production` | Match a production boot path for verification |
| `SECRET_KEY_BASE` | fixed local stand-in | Boots without `config/master.key` |
| `FORCE_SSL` | `false` | Keep `http://localhost:3000` working for curl/scripts |
| `WEB_CONCURRENCY` | `1` | Single Puma worker locally |
| migrate command | `db:prepare` + `db:seed` | Ensures the 36 Combinations exist |

Also:

- `DATABASE_URL` still uses DB name `dynamic_pricing_development` (compose volume); only the **Rails env** is production.
- Production eager-loads and does **not** reload code from the bind mount — recreate web/cron after Ruby edits.
- Pause `block_ttl` stays **24h** in app code; use `reset_local_state.sh` to clear Redis between scenarios.
- Real deploys leave `FORCE_SSL` unset (defaults to SSL on).

### Local-fast pricing knobs

| Env | Default (app) | Local-fast | What it speeds up |
| --- | --- | --- | --- |
| `REFRESH_INTERVAL_MINUTES` | `4` | `1` | Cron tick cadence (app uses **minutes**) |
| `RELEVANCY_MINUTES` | `30` | `2` | Sweep membership window |
| `BREAKER_THRESHOLD` | `5` | `3` | Faster open |
| `BREAKER_COOL_OFF_MINUTES` | `5` | `1` | Cool-off watch |
| `MISS_PAUSE_CAP` | `200` | `3` | Trip `rate_pending` quickly |
| `CRON_PAUSE_CAP` | `800` | `30` | Sum with miss cap ≤ 1000 |
| `SYNC_TIMEOUT_SECONDS` | `2` | `2` | Miss lock TTL / waiter deadline |
| `CRON_TIMEOUT_SECONDS` | `10` | `5` | Faster cron failure paths |
| `BATCH_SIZE` | `36` | `36` | Unchanged |

`Calculation::FRESH_FOR` is still **5 minutes** and not ENV-backed. Scenarios **SQL-backdate** `expires_at` instead of sleeping.

## Reset between scenarios

```bash
./script/local_integration/reset_local_state.sh           # FLUSHDB redis db 0
./script/local_integration/reset_local_state.sh --calcs   # + DELETE calculations
./script/local_integration/reset_local_state.sh --all     # calcs + clear last_queried_at
./script/local_integration/reset_local_state.sh --targeted  # DEL Pause/Stoplight/miss-lock only
```

Combinations (catalog) are kept. After a fast-profile session, flush Redis (or `compose down`) so AOF does not keep a tripped Pause into the next day.

## Run scenarios

All scripts are executable. From repo root (with local-fast stack up):

```bash
./script/local_integration/scenarios/01_fresh_hit.sh            # A cold miss → hit
./script/local_integration/scenarios/02_miss_lock_stampede.sh   # B 20-way stampede
./script/local_integration/scenarios/03_rate_hold_cutover.sh    # C hold + SQL cutover
./script/local_integration/scenarios/04_miss_cap_rate_pending.sh # D miss Pause cap (reads boot cap)
./script/local_integration/scenarios/05_breaker.sh              # E stop rate-api → breaker
./script/local_integration/scenarios/06_cron_sweep.sh           # F needs jobs process
```

Useful env overrides:

```bash
STAMPEDE_N=20 HOLD_SECONDS=12 WAIT_COOL_OFF=1 WAIT_TICKS=2 BASE_URL=http://localhost:3000
```

### Scenario F — jobs process

Compose defines `interview-cron` (`./bin/jobs`). With local-fast (production + 1-minute refresh):

```bash
docker compose -f docker-compose.yml -f docker-compose.local-fast.yml up -d interview-cron
docker compose logs -f interview-cron
```

Foreground alternative:

```bash
docker compose exec interview-dev ./bin/jobs
```

`06_cron_sweep.sh` **exits clearly** if `interview-cron` is not running, and prints the commands above.

## What to look at

| Need | How |
| --- | --- |
| HTTP contract | Script stdout (`EXPECTED` / `OBSERVE`) + response JSON |
| Engine / miss join / breaker | `docker compose logs -f interview-dev` |
| Sweep ticks | `docker compose logs -f interview-cron` |
| Locks / Pause / Stoplight | Redis Commander http://localhost:8082 or `redis-cli` — see key comments in `lib.sh` |
| Rows / SQL | Adminer http://localhost:8081 or `rails runner` |

## Layout

```text
script/local_integration/
  README.md
  env.local.example
  lib.sh
  reset_local_state.sh
  scenarios/
    01_fresh_hit.sh … 06_cron_sweep.sh
docker-compose.yml              # + profile observability (adminer, redis-commander)
docker-compose.local-fast.yml   # production env + tiny knobs (A–F supported path)
```
