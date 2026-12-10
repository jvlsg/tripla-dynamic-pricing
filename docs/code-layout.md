# Code layout

Current map of this Rails 7.1 API-only app. Behavior is specified in [pricing-service-design-doc.md](pricing-service-design-doc.md).

`GET /api/v1/pricing` → `Api::V1::PricingController` (status, JSON, `Retry-After`) → `PricingService` (catalog, fresh `Calculation`, miss lock, engine on a miss).

## Folders

- `app/controllers` — HTTP only. `api/v1/pricing_controller.rb`.
- `app/services` — `PricingService` and `SweepCombinations`. `pricing_service/` holds the miss lock and the service error codes.
- `app/clients` — `CatalogClient` (allowlist of the 36 catalog rows) and `EngineClient` (`POST /pricing` on `rate-api`, shared breaker, miss and cron Pause limiters).
- `app/models` — `Combination` and `Calculation`. A calculation stays fresh for 5 minutes.
- `app/jobs` — `SweepCombinationsJob`, claimed by the cron process.
- `config` — routes, Postgres for the service and SQLite for tests, Solid Queue (`queue.yml`), the sweep schedule (`recurring.yml`), and `config/pricing` (boot settings plus the Redis and Postgres check).
- `db` — migrations for combinations, calculations, and Solid Queue. `seeds.rb` loads the 36-row catalog.
- `lib` — `Result`, `PricingLogger`, `UtcTimestamp`. Autoloaded.
- `bin` — `rails`, `jobs` (Solid Queue), `live-test`.
- `test` — Minitest. `bin/rails test` blocks outbound HTTP with WebMock. `test/live` runs through `bin/live-test` against a running stack.
- `script/local_integration` — manual scenario scripts. That folder's `up.sh` adds `docker-compose.local-fast.yml` and the observability profile.
- `bruno` — HTTP requests for the service and the engine.
- `docs` — design doc, this map, `docs/issues` (local tickets), `docs/agents`.
- `docker-compose.yml` — `rate-api`, Postgres, Redis, one-shot `migrate` (`db:prepare`), `interview-dev` (web, port 3000), `interview-cron`. Profile `observability`: Adminer and Redis Commander.

Prices are Postgres rows. Redis holds the miss lock, both Pause budgets, and the breaker.
