# Code layout

How this Rails 7.1 API-only app is arranged today, and the shape it grows into. File paths are constant names. `app/` is autoloaded and reloaded in development. `config.autoload_lib` also autoloads `lib/`, which is why `lib/rate_api_client.rb` is `RateApiClient` with no `require`.

Behavior, storage, budgets, and refresh policy are specified in [pricing-service-design-doc.md](pricing-service-design-doc.md). That document wins where this one disagrees. The cron is not the only caller of the Engine. Prices are rows in Postgres. Gem notes that this layout still assumes are in [library-findings.md](library-findings.md), under the same rule.

## What is here now

```
.
├── app/
│   ├── channels/application_cable/      # Action Cable boilerplate, no callers
│   ├── controllers/
│   │   ├── application_controller.rb    # empty ActionController::API subclass
│   │   └── api/v1/pricing_controller.rb # validation allowlists + JSON render
│   ├── jobs/application_job.rb          # Active Job boilerplate, no jobs
│   ├── models/application_record.rb     # Active Record boilerplate, no tables
│   └── services/
│       ├── base_service.rb              # result + mutable errors list
│       └── api/v1/pricing_service.rb    # one upstream call per request
├── bin/                                 # rails, rake, bundle, setup, docker-entrypoint
├── config/
│   ├── application.rb                   # api_only, load_defaults 7.1, autoload_lib
│   ├── routes.rb                        # GET /api/v1/pricing
│   ├── database.yml                     # SQLite for development, test, production
│   ├── puma.rb                          # 5 threads
│   ├── cable.yml
│   ├── environments/                    # dev and test use :null_store
│   ├── initializers/                    # CORS stub, filter params, inflections
│   └── locales/en.yml
├── db/seeds.rb                          # no db/migrate, no schema.rb
├── lib/rate_api_client.rb               # HTTParty client, class-level ENV.fetch
├── public/robots.txt
├── test/
│   ├── test_helper.rb                   # fixtures :all, no test/fixtures directory
│   └── controllers/pricing_controller_test.rb
├── Dockerfile                           # ruby:3.2.6-alpine, db:prepare then server
├── docker-compose.yml                   # this app + tripladev/rate-api
└── Gemfile
```

There is no `app/views`. `config.api_only = true` skips views, helpers, and the asset pipeline. There is no `spec/` directory. Tests are Minitest, which is what `rails new` generated. There is no mailer directory and no `db/migrate`.

`app/services/api/v1/pricing_service.rb` defines `Api::V1::PricingService`. That mirrors the URL version. The version belongs on the controller. Pricing behavior is domain code, so a later `Api::V2` controller should call the same service.

`lib/` is the usual home for generic code that is not this product's domain. The rate client is domain code. `app/clients/` is where it lives so it reloads with the rest of `app/`.

## Where a request goes today

```
config/routes.rb
  GET /api/v1/pricing
    → Api::V1::PricingController#index
        before_action :validate_params     # period, hotel, room allowlists
        → Api::V1::PricingService#run
            → RateApiClient.get_rate       # POST { attributes: [ one triple ] }
        → { "rate": ... } or { "error": ... } with 400
```

The controller owns the allowlists (`VALID_PERIODS`, `VALID_HOTELS`, `VALID_ROOMS`) and the HTTP status. The service owns the upstream call and a `valid?` / `errors` flag inherited from `BaseService`. Nothing between them stores a rate or its age.

## Target layout

One class per file. The path matches the constant. Version namespaces stay under `app/controllers`. Domain code does not get an `Api::V1` prefix.

```
app/
  controllers/
    application_controller.rb
    api/v1/pricing_controller.rb       # status, error envelope, request id
  clients/
    rate_api_client.rb                 # Faraday connection, batch body, parsed response
  contracts/
    pricing_query_contract.rb          # dry-validation allowlists, later a batch contract
  services/
    pricing/
      fetch_rate.rb                    # read Postgres, or the miss path under the Redis lock
      refresh_rates.rb                 # batched Engine call for relevant Combinations, write Calculations
  jobs/
    application_job.rb
    refresh_rates_job.rb               # Solid Queue recurring job. Does not take the miss lock.
  models/
    application_record.rb
    combination.rb                     # seeded catalog, last_queried_at
    calculation.rb                     # price, calculated_at, expires_at
config/
  initializers/
    redis.rb                           # Pause, Stoplight, miss lock. OpenTelemetry and Sentry stay deferred.
  cache.yml                            # only if Solid Cache is adopted later
  recurring.yml                        # Solid Queue schedule for the refresher
  queue.yml
openapi/
  v1.yaml                              # public contract; committee or skooma in tests
test/
  controllers/pricing_controller_test.rb
  clients/rate_api_client_test.rb
  contracts/pricing_query_contract_test.rb
  services/pricing/fetch_rate_test.rb
  services/pricing/refresh_rates_test.rb
  jobs/refresh_rates_job_test.rb
```

`BaseService` goes away when `fetch_rate` and `refresh_rates` return `dry-monads` results. Do not grow a second service base class beside that.

Leave `app/channels/` in place until Action Cable is actually removed from `config/application.rb`. It has no route and no caller. Do not add `app/views`.

### What each new directory is for

| Path | Responsibility |
|---|---|
| `app/controllers/api/v1/` | HTTP only. Read the contract result, call `fetch_rate`, render the rate or the error envelope. No upstream URL, no cache key, no TTL arithmetic. |
| `app/contracts/` | Input rules that must fail before any upstream call is spent. The three allowlists move here from the controller. |
| `app/clients/` | The upstream HTTP boundary. Knows the path, the token header, the batch JSON, and how a Faraday error looks. Does not know the 5-minute window. |
| `app/services/pricing/` | The 5-minute window, the miss lock, and the two Pause budgets. `fetch_rate` returns a Calculation that is still inside the window, or takes the miss path. `refresh_rates` is the cron's batched send. |
| `app/jobs/` | Schedule and the single retry for `refresh_rates`. The job does not take the miss lock. A user request does not enqueue a job to call the Engine. |
| `app/models/` | `combinations` and `calculations`, plus Solid Queue's tables. The current price is the newest unexpired Calculation. |
| `openapi/` | The document consumer clients are generated from. Tests assert the running response matches it. |
| `test/<same tree>` | One test file per class. Controller tests keep using the HTTP entrypoint. Client tests stub with `webmock`. Freshness tests move time. They do not record cassettes of the rate model. |

## Runtime processes

The code layout only holds if the refresh runs once.

| Process | Runs | Does not |
|---|---|---|
| Puma (`bin/rails server`) | `PricingController`, `fetch_rate`, the miss-path Engine POST under the Redis lock | The sweep |
| Solid Queue (`bin/jobs`) | `RefreshRatesJob` on the configured interval | Serve user traffic, take the miss lock |

Both processes share PostgreSQL (`combinations`, `calculations`, Solid Queue) and Redis (Pause, Stoplight, the miss lock). SQLite in `config/database.yml` is the scaffold default. It is replaced before a second process polls the queue. More than one Puma process is safe. The cron stays at one replica. The miss lock stops two service processes from spending the miss budget twice on one Combination. It does not coordinate with the cron.

Development and test set `config.cache_store = :null_store` unless caching is turned on. A `fetch_rate` implementation that calls `Rails.cache` will look like a miss on every request until the test and development stores are set to a real store.

## Rails conventions worth keeping

- `config.api_only = true`. No views, no helpers, no asset pipeline.
- Controllers stay thin. The existing controller already delegates the fetch. The allowlists are the part that moves out.
- Minitest and `test/`, matching the generated suite. RSpec would only be for `rswag`, which is called out in the library notes as a poor trade.
- Configuration comes from the environment, read when the Faraday connection and the Redis pool are built. Not from constants evaluated at class load, and not from a token literal in source.
- `bin/setup` and `bin/rails` stay the entrypoints. The Dockerfile's boot command (`db:prepare` then the server) gains a job process beside it. It does not grow a second copy of the refresher inside Puma.
