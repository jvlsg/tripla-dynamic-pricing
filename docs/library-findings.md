# Library findings

Research notes for making this Rails 7.1.5 / Ruby 3.2.6 pricing proxy production-ready as it grows. The scaffold stays on Rails 7.1. Faraday, OpenTelemetry, and Solid Queue all run on this version. Rails 8.1 event reporting is a later upgrade, not a prerequisite.

Constraints these choices are built around:

- 4 periods × 3 hotels × 3 rooms = 36 distinct keys
- A served rate for a `(period, hotel, room)` is valid for at most 5 minutes
- The upstream `POST /pricing` allows 1,000 requests per day per token, and accepts a batch in `attributes`
- The service must support at least 10,000 user requests per day

Refreshing each of the 36 keys on its own every 5 minutes is 10,368 upstream calls a day. One batched POST every 5 minutes is 288. Web processes read the cache. One job performs the refresh and owns the daily counter.

## Adopt

| Concern | Choice | Why |
|---|---|---|
| Logs | `rails_semantic_logger` | JSON to stdout. Structures application events, not only the request line. Current 5.x line (5.2.0, October 2026). |
| Traces and metrics | OpenTelemetry SDK + OTLP exporter | Explicit instrumentation gems: Rack, Rails, Faraday, Redis, Active Job. A collector sits in front of whatever backend stores them. |
| Exceptions | `sentry-ruby`, `sentry-rails` | Grouping, releases, and alerts. Leave Sentry performance tracing off (`traces_sample_rate = 0`) so OpenTelemetry owns spans. |
| Outbound HTTP | Faraday + `faraday-retry` | JSON middleware, separate open/read/write timeouts, token and base URL read when the connection is built. `opentelemetry-instrumentation-faraday` (0.33) creates the upstream span. |
| Failure isolation | Stoplight | Maintained (5.3.5, September 2025). Memory store on one process. Redis/Valkey store once more than one process must agree the upstream is down. Ruby 3.2–3.4 in its support policy. |
| Shared hot state | Redis or Valkey via `:redis_cache_store` | The 36 rates, a single-flight lock (`SET NX`), and the daily upstream counter. Dedicated instance, `maxmemory`, `allkeys-lfu`. |
| Jobs | Solid Queue on PostgreSQL | One refresher process. Recurring jobs are built in. Rails guides treat it as the default Active Job backend from Rails 8; the gem runs on 7.1. Volume here is one batch a few times an hour. |
| Database | PostgreSQL | Replaces SQLite before a second app or job process. Solid Queue wants row locks and `FOR UPDATE SKIP LOCKED` once more than one process polls. |
| Input contracts | `dry-validation` | One contract per endpoint. Composes when the API accepts a batch. The controller allowlists are enough for three flat query params and stop being enough for nested input. |
| Service results | `dry-monads` | `Success` / `Failure` across cache, quota, and the client. `BaseService`'s mutable `errors` array does not compose once one service calls another. |
| Public contract | OpenAPI 3, checked with `committee` or `skooma` | Keeps Minitest. Consumer SDKs come from OpenAPI Generator later. The Ruby generator is marked stable. |
| Client tests | `webmock` | Pointed at Faraday, so tests cover headers, the batch body, and parsing. |

### Faraday connection

Build one connection object at boot:

- JSON request and response middleware, so callers never branch on a raw `String` body versus a `Hash`. The scaffold's `PricingService` does exactly that: `JSON.parse` on success, `rate.body['error']` on failure. HTTParty leaves `body` as a String unless `format :json` is set, so the failure path does not match a real response.
- Token and base URL from the environment at connection build time. `RateApiClient` freezes both with `ENV.fetch` when the class loads, and the token default is the public assignment token.
- Separate open, read, and write timeouts. A slow model has to stop occupying a Puma thread.
- `faraday-retry` only for connect failures and 502/503/504. Do not retry 429. A retry spends the daily budget.

Map breaker-open, timeout, and upstream 5xx to a different error from a bad `period`. Those are not HTTP 400.

### Cache expiry

`Rails.cache` stays the API. `race_condition_ttl` is the wrong stampede tool. It keeps serving the previous value while one process refreshes, which can outlive `expires_in`. Refresh early (around 4 minutes), take the lock, and let everyone else read the still-valid entry. Serve nothing older than 5 minutes.

`RedisCacheStore` does not expire keys unless `expires_in` is set, and the Rails guide says a cache Redis and a durable queue Redis must not be the same server.

### Telemetry

Three signals, one pipeline each.

Logs go to stdout as JSON. Put the Rails request id and the active OpenTelemetry trace id on every line. Do not send application logs through the OpenTelemetry Logs SDK yet. That Ruby SDK is still pre-1.0. Stdout plus a collector is the stable path. Traces and metrics over OTLP are stable.

Skip `opentelemetry-instrumentation-all`. It pulls instrumentations for libraries this app does not use. Leave `/up` untraced. Obfuscate Active Record statements if SQL spans are enabled.

Auto-instrumentation will not invent the numbers this service is judged on. Add them as OpenTelemetry instruments:

- cache hit and miss
- age of the rate actually served
- upstream calls and latency
- quota consumed today

Liveness is Rails' `/up`. Readiness may check Redis. Readiness must not call the rate model, or a slow model restarts the process.

### Consumer clients

Publish an OpenAPI 3 document for `GET /api/v1/pricing` and assert responses against it in the existing Minitest suite. `committee` is the Rack middleware. `skooma` is the smaller Minitest-friendly assertion library.

`rswag` generates the document from request specs and depends on RSpec. The project is seeking maintainers. This app uses Minitest. Switching test frameworks to gain a generator is a poor trade.

Generate consumer SDKs with OpenAPI Generator when a second consumer needs one. A hand-written client gem drifts the moment the error envelope changes.

`vcr` cassettes are a poor source of truth for a 5-minute freshness rule. Time helpers cover that. `webmock` covers the HTTP shape.

## Changed from the take-home reading

The first pass optimized for a single container and a small diff. These are the swaps that stop being true once a second process exists.

| Earlier option | Production choice | What forced the change |
|---|---|---|
| `Rails.cache` `:memory_store` | `:redis_cache_store` | A second Puma worker or host splits a process-local cache and multiplies upstream calls. Dev and test currently set `:null_store` unless `bin/rails dev:cache` has been run. |
| `race_condition_ttl` | Refresh early, lock with `SET NX` | The race window serves a value past `expires_in`. This rate has a hard 5-minute cap. |
| Lazy fetch per request | One recurring refresh job | 36 independent refreshes every 5 minutes is 10,368 upstream calls. One batch every 5 minutes is 288. |
| HTTParty | Faraday | No middleware, one coarse timeout, no OpenTelemetry instrumentation. `http.rb` is the better pick for streaming or a native parser. This payload is small JSON. |
| Timeout, then a 503 | Stoplight in front of Faraday | A slow model occupies Puma threads until the timeout. The breaker fails fast after repeated failures. |
| Sidekiq, GoodJob, or `rufus-scheduler` | Solid Queue | Job volume is tiny. Sidekiq wants Redis, and that Redis must not be the cache. GoodJob is Postgres-only and ahead on batch callbacks and pickup latency, which this refresher does not need. An in-process scheduler runs once per worker. |
| `ActiveModel::Validations` | `dry-validation` | Allowlists work for three query params. Nested batch input wants a contract that is not an Active Record model. |
| `BaseService` errors array | `dry-monads` | A mutable errors list does not compose. Interactor-style gems (`interactor`, `active_interaction`) hide the result in a context hash. |
| Ad hoc `{ rate: }` / `{ error: }` forever | OpenAPI document now, generated clients later | A serializer (`alba`, `blueprinter`) earns a place when the document grows past a rate field and a stable error envelope. |
| `lograge`, or Yabeda plus Prometheus | `rails_semantic_logger` + OpenTelemetry | `lograge` is current (0.16.0, November 2026) and only collapses the request log. Running it beside semantic_logger means two subscribers. Yabeda would be a second metrics pipeline. |
| Circuitbox or Semian | Stoplight | Semian is a C extension and SysV bulkhead. Shopify's own docs say not to add it casually. Circuitbox is smaller and has a quieter maintenance record. |

## Leave out until there is a concrete need

| Leave out | Until |
|---|---|
| Sidekiq | Sustained job throughput is in the thousands per minute, on a Redis that is not the cache. Solid Queue's published comfort zone is on the order of 1,000 jobs per minute. |
| Solid Cache | The cache is a large, durable fragment store. This working set is 36 short-lived keys plus a lock and a counter. Solid Cache expiry is FIFO and approximate. TTLs under a minute mean constant inserts and deletes in Postgres. `delete_matched` is unimplemented. |
| `rack-attack` | Inbound abuse appears. The budget at risk is the outbound token. |
| alba, blueprinter, JSON:API | The response grows past a rate and one error envelope (stable code plus request id). |
| A hand-written consumer SDK | A second consumer needs a client. Generate it from the OpenAPI document. |
| Semian | You need process-wide bulkheads and will operate a C extension. |
| `opentelemetry-instrumentation-all` | You would rather pull every instrumentation than list Rack, Rails, Faraday, Redis, and Active Job. |
| OpenTelemetry Logs SDK | The Ruby logs SDK reaches 1.0. Until then, JSON on stdout. |
| Rails 8 upgrade as blocking work | You want `ActiveSupport::EventReporter` (`Rails.event`, added in 8.1). Nothing in the adopt list waits on it. |
| `rack-cors` | A browser calls this API. The gem and initializer are already sketched and commented out. |
| Scout, New Relic, Skylight | The company already runs that backend. Point OTLP at it instead of adding a third pipeline next to Sentry and OpenTelemetry. |

## Scaffold behavior the libraries are meant to replace

These are properties of the current code, not of the gems:

- `PricingService#run` calls `RateApiClient.get_rate` on every request. Nothing stores `fetched_at`.
- `RateApiClient.get_rate` sends a one-element `attributes` array. The upstream contract is a batch, and the daily limit is per HTTP request.
- Success parses `rate.body` as JSON. Failure indexes `rate.body` as a Hash. The failure test stubs a Hash, so it passes against a double and misses a real HTTParty response.
- A 200 whose `rates` array has no matching triple leaves `@result` nil, `valid?` stays true, and the controller returns `200` with `{ "rate": null }`.
- Every upstream failure is rendered as `400`, including quota, 5xx, and timeouts.
- `JSON.parse` is unguarded. A non-JSON body becomes a 500.
- Network errors from HTTParty are not rescued, so a down model is Rails' 500 rather than the `{ "error": ... }` body used for bad input.
- Rates are strings (`"12000"` in the upstream docs). The scaffold returns them unchanged.
- `config/environments/production.rb` sets `force_ssl`. Behind a TLS terminator that is right, together with `assume_ssl`. On the current compose port it redirects plain HTTP.
- Active Job, Action Cable, SQLite, and `db/seeds.rb` are generator leftovers. Use the database and the job base class. Action Cable has no caller.
