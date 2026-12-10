# Local setup

Run this from the repo root. `./up.sh` and `./down.sh` use `docker-compose.yml` only. `bin/live-test` expects that base stack.

`script/local_integration/up.sh` is a separate loop: it overlays `docker-compose.local-fast.yml` and the observability profile for the manual scripts in that folder. That README prefers `bin/live-test`.

## Start and stop

```bash
./up.sh
./down.sh
```

`./up.sh` is `docker compose -f docker-compose.yml up -d --build`.

Services: `rate-api`, Postgres, Redis, `migrate` (`./bin/rails db:prepare`), `interview-dev` (web on port 3000), `interview-cron` (`./bin/jobs`). On a new Postgres volume, `db:prepare` loads the schema and `db/seeds.rb` (the 36-row catalog).

`./down.sh` is `docker compose -f docker-compose.yml --profile observability down -v --remove-orphans`. Postgres and Redis volumes are deleted. The profile is included so Adminer and Redis Commander stop when they were started.

Sample request:

```bash
curl 'http://localhost:3000/api/v1/pricing?period=Summer&hotel=FloatingPointResort&room=SingletonRoom'
```

## Observability

Off unless you enable the compose profile. `./up.sh` does not pass it.

```bash
docker compose --profile observability up -d
```

Adminer: http://localhost:8081. Redis Commander: http://localhost:8082.

## App tests

The stack is up. The suite runs inside `interview-dev`, uses SQLite, and does not call `rate-api`.

```bash
docker compose exec interview-dev ./bin/rails test
```

One file:

```bash
docker compose exec interview-dev ./bin/rails test test/services/pricing_service_test.rb
```

## Integration tests

Base stack already up:

```bash
docker compose exec -T interview-dev ./bin/live-test
```

One file:

```bash
docker compose exec -T interview-dev ./bin/live-test test/live/concurrent_requests_share_one_miss_lock_test.rb
```

The default run loads the other files in `test/live` in one process, then `test/live/serves_past_rate_api_daily_cap_test.rb` in a second process.
