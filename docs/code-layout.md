# Code layout

Current map of this Rails 7.1 API-only app. Behavior is specified in [pricing-service-design-doc.md](pricing-service-design-doc.md).

`GET /api/v1/pricing` → `Api::V1::PricingController` → `PricingService`.

## Folders

- `app/controllers` — HTTP layer
- `app/services` — Core logic ofpricing and the sweep. `pricing_service.rb`, `sweep_combinations.rb`.
- `app/clients` — catalog (i.e. Hotels, Rooms, Periods) and the rate engine. `catalog_client.rb`, `engine_client.rb`.
- `app/models` — stored rates. `combination.rb`, `calculation.rb`.
- `app/jobs` — wiring for the cronjob `sweep_combinations_job.rb`.
- `config` — Rails, database, queue, pricing boot. `routes.rb`, `recurring.yml`, `config/pricing`.
- `db` — schema and the catalog seed. `seeds.rb`.
- `lib` — shared types. `result.rb`.
- `bin` — process entrypoints. `rails`, `jobs`, `live-test`.
- `test` — Test suites. `bin/rails test` for the Unit tests suite; Integration tests through `bin/live-test`.
- `script/local_integration` — local stack and scenario scripts, for development ease `up.sh`, `docker-compose.local-fast.yml`.
- `bruno` — `Bruno` HTTP client requests.
- `docs` — design doc, this map, `docs/issues`.
- `docker-compose.yml` — `rate-api`, Postgres, Redis, and the app processes.
