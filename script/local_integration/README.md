# Local integration harness (scenarios A–F)

Quick-and-dirty bash pack for live compose validation. **Not** wired into `bin/rails test` or CI. João validates manually; scripts print `EXPECTED` / `OBSERVE` hints (soft compares, no hard CI assertions).

Scenarios **G/H are intentionally omitted**.

Plan reference: Project `docs/local-integration-testing-plan.md` §2 / §6.

## Prerequisites

- Docker Compose stack up (Postgres, Redis, `rate-api`, `interview-dev`)
- Host tools: `curl`, `jq`, and either GNU `parallel` or `xargs -P`
- Optional but recommended: `docker-compose.local-fast.yml` so Pause / breaker / refresh windows are tiny

## Bring-up

```bash
# From repo root — default + local-fast knobs (web + cron)
docker compose -f docker-compose.yml -f docker-compose.local-fast.yml up -d --build

# Smoke
curl -sS 'http://localhost:3000/api/v1/pricing?period=Summer&hotel=FloatingPointResort&room=SingletonRoom' | jq .
```

Local-fast knobs (see `env.local.example` and `docker-compose.local-fast.yml`):

| Env | Local-fast | Notes |
| --- | --- | --- |
| `REFRESH_INTERVAL_MINUTES` | `1` | Cron tick cadence (code uses **minutes**, not seconds) |
| `RELEVANCY_MINUTES` | `2` | Sweep membership window |
| `BREAKER_THRESHOLD` | `3` | Faster open |
| `BREAKER_COOL_OFF_MINUTES` | `1` | Cool-off watch |
| `MISS_PAUSE_CAP` | `5` | Trip `rate_pending` without 200 sends |
| `CRON_PAUSE_CAP` | `50` | Keep sum ≤ 1000 |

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

All scripts are executable. From repo root:

```bash
./script/local_integration/scenarios/01_fresh_hit.sh            # A cold miss → hit
./script/local_integration/scenarios/02_miss_lock_stampede.sh   # B 20-way stampede
./script/local_integration/scenarios/03_rate_hold_cutover.sh    # C hold + SQL cutover
./script/local_integration/scenarios/04_miss_cap_rate_pending.sh # D miss Pause cap
./script/local_integration/scenarios/05_breaker.sh              # E stop rate-api → breaker
./script/local_integration/scenarios/06_cron_sweep.sh           # F needs jobs process
```

Useful env overrides:

```bash
STAMPEDE_N=20 HOLD_SECONDS=12 WAIT_COOL_OFF=1 WAIT_TICKS=2 BASE_URL=http://localhost:3000
```

### Scenario F — jobs process

Compose already defines `interview-cron` (`./bin/jobs`). With local-fast:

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
| Locks / Pause / Stoplight | `docker compose exec redis redis-cli` — see key comments in `lib.sh` |
| Rows | `docker compose exec interview-dev ./bin/rails runner '…'` |

## Layout

```text
script/local_integration/
  README.md
  env.local.example
  lib.sh
  reset_local_state.sh
  scenarios/
    01_fresh_hit.sh
    02_miss_lock_stampede.sh
    03_rate_hold_cutover.sh
    04_miss_cap_rate_pending.sh
    05_breaker.sh
    06_cron_sweep.sh
docker-compose.local-fast.yml   # repo root, optional override
```
