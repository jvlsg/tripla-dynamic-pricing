# Dynamic pricing

## Architecture

Rails API in front of the pricing engine (`rate-api`). `GET /api/v1/pricing` goes to `Api::V1::PricingController`, which maps the `Result` to status, JSON, and `Retry-After`. `PricingService` checks the catalog, serves a fresh `Calculation` from Postgres, and on a miss takes the Redis lock and calls `EngineClient`. The client checks the shared breaker and the miss Pause budget, then posts to the engine. `interview-cron` (`bin/jobs`) runs `SweepCombinationsJob` on the cron budget. Redis holds the miss lock, the breaker, and both budgets. Compose runs `rate-api`, Postgres, Redis, a one-shot `migrate`, the web process, and the cron process.

## How to run

```bash
./up.sh
./down.sh
```

`./up.sh` builds and starts the base stack. The API listens on port 3000. `./down.sh` stops the stack and deletes the Postgres and Redis volumes.

```bash
curl 'http://localhost:3000/api/v1/pricing?period=Summer&hotel=FloatingPointResort&room=SingletonRoom'
```

Optional Adminer (`http://localhost:8081`) and Redis Commander (`http://localhost:8082`):

```bash
docker compose --profile observability up -d
```

## How to test

With the stack up:

```bash
docker compose exec interview-dev ./bin/rails test
docker compose exec -T interview-dev ./bin/live-test
```

The first command is the Minitest suite. The second runs the local integration tests against this stack.
