## 1. Summary

Engineering design for the pricing service.

This document is the spec. Where [code-layout.md](code-layout.md) or [library-findings.md](library-findings.md) disagree with it, this document wins.

## 2. Related Documents

- [../README.md](../README.md) — the assignment
- [code-layout.md](code-layout.md) — scaffold map. Withdrawn where it describes a job-only refresh or prices stored in Redis.

## 3. Context and Motivation

### 3.1 Background

At Tripla, we use a dynamic pricing model for hotel rooms. Instead of static, unchanging rates, our model uses a real-time algorithm to adjust prices based on market demand and other data signals. This helps us maximize both revenue and occupancy.

Our Data and AI team built the `Pricing Engine` a powerful model to handle this, but its inference process is computationally expensive to run. To make this product more cost-effective, we analyzed the model's output and found that a calculated room rate remains effective for up to 5 minutes.

### 3.2 Problem

- `Pricing Engine` runs are expensive, and it has a hard rate limit of 1k requests / day. The current implementation calls it for all requests, and we expect +10k requests / day. 
- The current implementation is immature in terms of observability and fault tolerance. 
- Pricing data is not stored, and we loose all historical information

## 4. Glossary

| Term                        | Definition                                                                                                                                                          |
| --------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Pricing Engine, or Engine   | Aka `rate-api`. Computes the current price for a Combination. Exposes `POST /pricing` only.                                                                        |
| Pricing Service, or Service | Aka `proxy`. API for the current price of a Combination, and for the Calculations we have stored.                                                                  |
| Period                      | Season: `Summer`, `Autumn`, `Winter`, `Spring`.                                                                                                                     |
| Combination                 | One Engine triple `(period, hotel, room)`. `room` is a room type (`SingletonRoom`, `BooleanTwin`, `RestfulKing`), not a physical door. The catalog is the 36-row cartesian product. |
| Calculation                 | A price for a Combination: the price string, when this Service accepted it, and when it expires.                                                        |
| Price, or `rate`            | The integer amount on a Calculation. The Engine may send it as a string of digits (`"15000"`). The HTTP body renders that integer as a string. This is not an Engine request rate. |
| Engine request budget       | How many `POST /pricing` calls this Service sends per period. Two Pause actions in Redis. Not the price.                                                            |

## 5. Requirements and Scope

Refactor and expand the service that acts as an intermediary to our dynamic pricing model. 
Provide an API spec FE clients can use to query this data.

This service will be responsible for providing rates to our users while respecting the operational constraints of the expensive model behind it.

### 5.1 Functional requirements / supported use cases

- As a user, I can query the current price of a room type in a hotel for a Period.
- As a user, the price I am served is the newest Calculation still inside 5 minutes.
- As an user / internal user, I can query stored Calculations for a Combination. History is the Calculations we fetched. A Combination nobody has asked for has no rows, and a relevant one can miss a window. Gaps are acceptable. **Out of scope for initial release** — see §5.4 and the `GET /api/v1/pricing/history` contract below;

### 5.2 Non-functional requirements

#### Freshness

Serve the newest Calculation whose `expires_at` is still in the future. Five minutes is a maximum age. A newer successful Calculation is what readers see as soon as it is stored.

#### Throughput & Budget

The Service must acommodate at least 10k RPD without violating the max 1k RPD of the Pricing Engine. 

#### Scalability

The initial data set is of 36 rooms. Our design MUST be robust enough to handle a growth in scale up to 100x (exact Number TBD).

#### Hardcoded data

The service currently has hardcoded data throughout its code (RATE_API_TOKEN, hotel and room names, etc). We MUST take steps to compartimentalize these references so the core code is sufficiently decoupled from hardcoded data, and migration to production is trivial.

#### Error Handling

An Engine failure fails the user's request only when there is no other recourse (i.e. no fresh Calculation stored and the Engine fails).

The Service returns the last expired Calculation, if one is available, but the frontend decides whether to display it or not.

### 5.3 Prior decisions and fixed constraints

- Engine quota: 1,000 `POST /pricing` requests per day per token. This Service counts its own sends and does not read the Engine's counter.
- Engine API: `POST /pricing` with an `attributes` array. The documented response is a `rates` array of prices. No history endpoint, and no timestamp on a price.
- Catalog: 4 periods × 3 hotels × 3 room types = 36 Combinations. A batch of 36 fits in one POST (manual test).

### 5.4 Out of scope

- Managing (adding, removing) hotels and rooms. The Engine depends on the seeded values.
- Retention. Keep every stored Calculation. No purge job.
- Authentication and authorization. The current-rate route ships without it. Authz can be added later.
- Numeric SLOs and an observability stack beyond structured logging.
- `/api/v1/pricing/history` - we'll shift focus to polish the core deliverables instead. The contract and intent remain in §8 (`GET /api/v1/pricing/history`) so a future ticket can implement it without redesigning the API. Stored Calculations stay the source of truth for that later read path.

## 6. High-Level Design

The Service will not only act as a simple 'proxy' to the Engine, but will store computed rates in its database, so that we can:

- provide users with the newest price still inside 5 minutes
- keep the Calculations we fetched. Full coverage of the catalog is not required. Gaps are acceptable.

## 7. Alternatives Considered

How the Service decides when to call the Engine. Storage, the 5-minute validity rule, and the user-facing error contract are shared. The options differ in which combinations get fetched, and whether a user request ever waits on the Engine.

### 7.1 Request Budgeting

A Combination served continuously has to be refreshed at least every 5 minutes, which is 288 refreshes per day. Refreshing a minute early, so one retry still lands before expiry = 360 per day. 

As the limiting factor is the Engine rate limit, not user requests, we ignore it for the budgeting.

**Golden ratio**

Requests per day are `ceil(# Combinations / Batch limit) × (1,440 / cadence minutes)`, and `ceil(# Combinations / Batch Limit)` is the POSTs per sweep that has to stay under that ceiling. 

WIthin the 5 minute window, the the budget allows `1,000 / 288 ≈ 3.47` POSTs per sweep of all Combinations. Three POSTs fit, at 864 requests/day with 136 spare.  The same ratio at the 4-minute cadence is `1,000 / 360 ≈ 2.78`, so two POSTs. 

The first three number columns use the largest confirmed limit (36). The last two are the smallest batch that brings the sweep back under the ceiling: `ceil(sweep / 3)` for the 5-minute budget, `ceil(sweep / 2)` for the 4-minute budget. Both land on a full use of the allowed POSTs, 864 and 720 requests/day.

| Sweep        | POSTs @, batch lim = 36 | RPD @ 5 min, batch lim = 36 | RPD @ 4 min, batch lim = 36 | Min batch size @ 5 min | Min batch size @ 4 min |
| ------------ | ----------------------- | --------------------------- | --------------------------- | ---------------------- | ---------------------- |
| 36 (today)   | 1                       | 288                         | 360                         | 12                     | 18                     |
| 360 (10×)    | 10                      | 2,880                       | 3,600                       | 120                    | 180                    |
| 3,600 (100×) | 100                     | 28,800                      | 36,000                      | 1,200                  | 1,800                  |

Per-Combination calls, with no batching are **prohibitively** expensive at 288 requests per day for each Combination.

History volume tracks the same set. A 5-minute series is 288 rows per Combination per day. The full catalog today is about 10,000 rows per day. The 100× catalog, fully sampled, is about 1,000,000 rows per day.

### 7.2 Shared baseline

Every option below does the following.

- Persist each successful Calculation, including when the amount is unchanged. `calculated_at` is when this Service accepts the response, in UTC. The Engine payload has no timestamp. `expires_at` is `calculated_at` plus 5 minutes. The served price is the newest Calculation with `expires_at` in the future. A newer one replaces it immediately.
- Serve reads from any number of web processes. Concurrent sync misses for one Combination share a Redis lock so the miss budget is spent once. The cron does not take that lock.
- On repeated Engine failures, one Stoplight breaker stops both workloads until the cool-off passes. Both workloads share one failure count.

### 7.3 Option A - Background Fetching for all

We implement a single background job (cronjob) to make batch requests to the Engine for all rooms, refreshing the data once every freshness window. (E.g we could run it a bit early, around 4 minutes, so a retry still finishes before the previous rates expire.) Each run sweeps the catalog using as few batch POSTs as the Engine API allows. We store every computation that comes back (the Combination, the rate, when we got it).

If one page succeeds and the next fails, we keep the successes and retry the failed page. While the previous rates are still inside the 5 minutes, a failed run does not fail the user's request. Once they age out, the whole catalog goes stale together. Breaker on top, so a down Engine doesn't eat the day's 1k on retries.

The service responds to user requests by reading from the DB, not calling the Engine directly. 

(We could do a cold start, or a Combination the last run didn't cover: nothing fresh yet. Descriptive error. We don't call the Engine from that user request.)

The DB stores the full rate history for every Combination, including ones no one queried. 288 rows per Combination per day, ~10k rows/day today. ~1M/day at 100×, if we could afford to fetch them.

Fits the 1k cap while one sweep is a handful of POSTs. Today the sweep is one POST: 288/day, or ~360 on the 4 minute cadence. See the budget table.

| Pros                                                                                                                                                                   | Cons                                                                                                                                                           |
| ---------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| + Fault tolerant. We can Run the job with some leeway before the 5 minute window expires. Any transient failures from the Engine can be retried immediately afterwards | - Fragile to increases in Combinations, as it proportionally puts pressure on the Engine. If Combinations > ~100 , the current batch size will no longer work. |
| + Takes full advantage of the Batch capability of the `rate-api`                                                                                                       | - Somewhat naively assumes all Combinations have equal relevancy. We pay for compute and sorage of Combinations nobody queries.                                |
| + Users never wait on the Engine. A traffic spike does not spend the token.                                                                                            | - One stuck job stales the whole catalog at once. Nothing fetches a Combination the job hasn't reached.                                                        |
| + We get the full price history for every Combination, even ones no user looked up. Potentially interesting for analytics                                              |                                                                                                                                                                |
| + A single workload - the job - owns the request budget.                                                                                                               |                                                                                                                                                                |

- **Decision**: REJECTED - See Option B decision

### 7.4 Option B - Background Fetching for most relevant (CHOSEN)

A variant of option A, where we keep track of the most relevant Combination and only include those in the job's request - to avoid wasted computations for rooms that are not being actively queried by users.

If a user queries for a Combination that has no fresh Calculation, the Service marks it relevant and calls the Engine synchronously. The sync timeout defaults to 2 seconds. Concurrent sync calls for that Combination share a Redis lock, so they spend the miss budget once. The cron does not take the lock.

The 1,000 POST/day budget is split across two Pause actions: a cron cap and a miss cap. Defaults are 800 and 200. Both are configuration. Past the miss cap, the request gets `rate_pending` and the cron can pick the Combination up on a later tick.

A Combination stays relevant for 30 minutes after the last valid `GET /api/v1/pricing`. History exists only for Combinations that were refreshed.

| Pros                                                                                                                                     | Cons                                                                                                                                                                                 |
| ---------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| + Flexible and more scalable - as we can tune relevancy criteria, allowing the system to operate further as the Combination space grows. | - More operation overhead as configurations - relevancy criteria, equest budget split between job and service - need to be optimized.                                                |
| + Decreases potentially wasted computations, optimizing costs.                                                                           | - History has gaps. We only recorded Combinations someone asked for.                                                                                                                 |
| + Can be marshelled into Option D with minimal changes.                                                                                  | - The miss is synchronous. That user waits, and if the Engine fails, that request fails.                                                                                             |
|                                                                                                                                          | - More complex implementation & violation of single-responsability principle, as need to split request budget / circuit breaker between 2 workloads because both may call the Engine |

- **Decision**: CHOSEN. Flexibility is the reason: the remembered set, the two caps, and the cadence are configuration, so the same code can run closer to Option A or Option D when the catalog or the Engine limits change.

### 7.5 Option C - On-demand single-flight

No "hot" Combinations -  the read path looks up the latest Calculation. When it is missing or older than 5 minutes, that request calls the Engine for the one combination and waits. A shared lock collapses concurrent requests for the same combination into one call. The Calculation is stored on success. On failure the request gets a descriptive error, and nothing is served in its place unless we adopt the expired-rate answer in the open questions.

There is no leeway. The user who crosses the 5-minute boundary is the one waiting, and the one who sees the failure. The breaker and a short cooldown still apply, so a down Engine does not turn every subsequent request into another POST.

Batching does not happen  - Each combination expires on its own clock, and the call goes out at the moment of the miss.

A combination queried all day costs about 288 requests. Three such combinations cost about 864. The full catalog of 36, all day, costs about 10,368 and does not fit. Sparse traffic is cheaper than that ceiling: a combination touched in one burst per hour costs about 24 requests that day, not 288.

History is a trace of demand. A combination queried once an hour has about 24 points, not a 5-minute series.

| Pros | Cons |
| --- | --- |
| + The smallest system that honors the 5-minute rule. No scheduler to operate. | - A continuously hot catalog of 36 does not fit in 1,000 requests, because each combination is its own POST. |
| + Idle combinations cost nothing. A burst pays once per window, not once per user request. | - The request that refreshes a combination waits on the Engine. There is no earlier tick in which to retry before a user is blocked on it. |
| + The shared lock keeps a popular combination from spending more than one call per window. | - The batch API sits unused, which is where the per-combination cost comes from. |
| + A failed call affects the combination being refreshed. The rest of the catalog stays as it was. | - History is sparse and follows traffic. A quiet combination has nothing for the internal query to return. |

- **Decision**: REJECTED. inability to Handle 36 hot combinations and no use of batching is unsustainable.

### 7.6 Option D - Fetching most relevant with limited sweeps

This is a variant of Option B with two important distinctions: We now sort based on Relevancy (instead of a boolean check), and we introduce an allowance of POSTs per run.

Each run, the job takes the combinations that are stale or past the refresh threshold, orders them by relevancy, and sends only as many batches as this runs's allowance. The allowance paces the surviving budget across the day and keeps a reserve for retries. (Spent evenly, a 4-minute cadence with 200 requests held back is about two POSTs per run: about 72 combinations at a batch cap of 36). 

Relevancy is most recently queried, and Combinations that do not fit in the allowance are left stale on purpose.

The budget for synchronous fetching of 'misses' is smaller on purpose, to give greater priority to the job. Once it is gone, the answer stays "no current rate" until a later tick admits the combination.

The cap is always met, because the cap is an input. What gives is coverage. The highest-priority combinations stay inside 5 minutes. The tail is explicitly unpriced, not silently stale. History exists only for combinations that were admitted.

| Pros                                                                                         | Cons                                                                                                                                                                                |
| -------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| + Fits any catalog size. The daily cap defines how many combinations can be current at once. | - Least optimal in terms of UX - As catalog size grows eventually combinations a user asked for have no current rate, by policy, even while the Engine is healthy.                  |
| + Pacing keeps a morning spike from spending the token before evening.                       | - Freshness becomes partial. The internal history query shows the combinations we could afford, which will skew toward whatever the priority function rewards.                      |
|                                                                                              | - Priority, fairness, and the pace are product choices. A wrong priority function starves combinations we meant to keep current.                                                    |
|                                                                                              | - Two user-visible outcomes (a rate, or a deliberate unavailable) have to be obvious in the API, or clients will treat "unavailable" as a transient 500 and retry into the reserve. |

- **Decision**: REJECTED - See Option B decision

### 7.7 How the options relate

They are one design with the knobs turned differently.

- Option C fetches a single combination at the moment a read finds it stale, on the request path.
- Option B keeps refreshing a remembered set through intervals where no read arrives, and uses Option C's synchronous call when a member of that set has gone stale.
- Option A is Option B with the remembered set equal to the whole catalog, so the synchronous path stays unused.
- Option D is the admission rule for the set produced by A, B once that set is larger than the calls left in the day.

---

## 8. Detailed Design

### 8.1 Interfaces and contracts

#### `GET /api/v1/pricing`

Required query parameters: `period`, `hotel`, `room`. A stored Calculation still inside its window and a successful synchronous Engine call return the same body. `error.message` is written by this Service.

**200**

| Field | Required | Meaning |
| --- | --- | --- |
| `rate` | yes | The rate being served. |
| `calculated_at` | yes | When this Service accepted the Engine response, UTC. |
| `expires_at` | yes | When this Service stops serving it. |

```json
{
  "rate": "15000",
  "calculated_at": "2026-11-29T09:00:00Z",
  "expires_at": "2026-11-29T09:05:00Z"
}
```

**Errors**

`error` is on every non-200. 

`last_expired_rate` is on `rate_pending`, `engine_unavailable`, `engine_timeout`, `engine_error`, and `lock_timeout` if a previous Calculation is available, and omitted otherwise. Its `expires_at` is in the past. 

We leave up to the Frontend the decision of whether or not to display this expired rate.

The status and `Retry-After` are unchanged by its presence. `missing_parameter` and `invalid_parameter` never include it.

| Field                           | Required                   | Meaning                                                                       |
| ------------------------------- | -------------------------- | ----------------------------------------------------------------------------- |
| `error.code`                    | yes                        | One of the codes below.                                                       |
| `error.message`                 | yes                        | Text below.                                                                   |
| `error.request_id`              | yes                        | Id of this request.                                                           |
| `last_expired_rate`             | no                         | Last stored Calculation. Non-nullable. Absent, not null, when none is stored. |
| `last_expired_rate.rate`        | when the parent is present |                                                                               |
| `last_expired_rate.calculated_at` | when the parent is present |                                                                               |
| `last_expired_rate.expires_at`  | when the parent is present |                                                                               |

```json
{
  "error": {
    "code": "engine_unavailable",
    "message": "The pricing model is temporarily unavailable, so no new rate was requested.",
    "request_id": "6f1c0b2e-9a4d-4e1a-8c3b-1d2e3f4a5b6c"
  },
  "last_expired_rate": {
    "rate": "15000",
    "calculated_at": "2026-11-29T08:40:00Z",
    "expires_at": "2026-11-29T08:45:00Z"
  }
}
```

| Status | `error.code` | `error.message` | When |
| --- | --- | --- | --- |
| 400 | `missing_parameter` | Missing required parameters: period, hotel, and room. | A required parameter is absent or blank. |
| 400 | `invalid_parameter` | Invalid period. Must be one of: Summer, Autumn, Winter, Spring. | Names the rejected field and its allowlist. |
| 503 | `rate_pending` | The service can't request a rate now. Try again later. | No fresh Calculation, and the miss budget is spent, so this request does not call the Engine. `Retry-After` is set. |
| 503 | `engine_unavailable` | The pricing model is temporarily unavailable, so no new rate was requested. | The circuit breaker is open. `Retry-After` is set. |
| 504 | `engine_timeout` | The pricing model did not respond in time. | The synchronous call went out and did not finish in time. |
| 502 | `engine_error` | The pricing model could not calculate a rate for this request. | The synchronous call went out and did not yield a usable rate. |
| 504 | `lock_timeout` | This room is already being priced, and that attempt did not finish in time. | A waiter reached the sync timeout without a shared outcome. The Engine was not called. `Retry-After` is the sync timeout. |

#### `GET /api/v1/pricing/history`

**Out of scope for this release** (see §5.4). Kept here as the intended contract for a later ticket. Easy to add once the current-rate path and cron sweep are solid: it only reads stored Calculations.

Would ship with no authentication (authz can be added later). The route is the internal history query from section 5.1.

Reads stored Calculations for one Combination. It does not call the Engine and does not change `last_queried_at`.

Required query parameters: `period`, `hotel`, `room`. Optional: `from` (inclusive) and `to` (exclusive) on `calculated_at`, `limit` (default 1, max 100), and `cursor`.

Rows are newest first (`calculated_at` descending, row id as the tie-break). Further pages move toward older rows, so a Calculation stored while a client is paging does not shift a page it already holds a cursor for. `next_cursor` is absent on the last page. Send it back unchanged with the same `period`, `hotel`, `room`, `from`, `to`, and `limit`.

A row is `rate` and `calculated_at`. `expires_at` stays on the current-rate response.

**200**

| Field | Required | Meaning |
| --- | --- | --- |
| `calculations` | yes | Empty when nothing in the window is stored. |
| `calculations[].rate` | yes | |
| `calculations[].calculated_at` | yes | |
| `next_cursor` | no | Opaque. Present when another page exists. |

```json
{
  "calculations": [
    { "rate": "15000", "calculated_at": "2026-11-29T09:00:00Z" },
    { "rate": "14800", "calculated_at": "2026-11-29T08:55:00Z" }
  ],
  "next_cursor": "opaque"
}
```

Errors use the same `error` object. This route has no `last_expired_rate`. Parameter errors for `period`, `hotel`, and `room` are the same 400s as `GET /api/v1/pricing`.

| Status | `error.code` | `error.message` | When |
| --- | --- | --- | --- |
| 400 | `invalid_parameter` | Invalid from. Must be an ISO-8601 timestamp. | `from` or `to` does not parse. The message names the field. |
| 400 | `invalid_parameter` | Invalid from. Must be earlier than to. | `from` is not before `to`. |
| 400 | `invalid_parameter` | Invalid limit. Must be between 1 and 100. | |
| 400 | `invalid_parameter` | Invalid cursor. | The cursor does not parse, or the other query parameters differ from the page that issued it. |

### 8.2 Data model and storage

`period` stays a code enum: `Summer`, `Autumn`, `Winter`, `Spring`.

`combinations`, seeded by migration with the 36 Engine triples:

| Column | Notes |
| --- | --- |
| `hotel` | |
| `room` | Room type. |
| `period` | |
| `last_queried_at` | UTC. Null until a valid pricing query. |

Unique index on `(hotel, room, period)`.

`calculations`:

| Column | Notes |
| --- | --- |
| `combination_id` | |
| `rate` | Integer amount accepted from the Engine. |
| `calculated_at` | UTC. When this Service accepted the response. |
| `expires_at` | `calculated_at` + 5 minutes. |

Index on `(combination_id, calculated_at)`. The current price is the newest row with `expires_at` in the future. Every accepted price is a new row.

### 8.3 Infrastructure

Four containers. The service and the cron run the same image with different commands (`bin/rails server` and `bin/jobs`). The service scales with traffic. The cron stays at one replica. Postgres and Redis are separate.

- **Service** serves reads and calls the Engine on a miss.
- **Cron** owns the sweep. 
- **Postgres** holds `combinations`, `calculations`, and Solid Queue. Prices are read from `calculations`. 
  - While a NoSQL could be interesting given the data's lack of relationality, we'll go with SQL as it is a 1st class citizen on Rails
- **Redis** holds the two Pause budgets, the Stoplight state, and the miss-path lock. Persistence is on, so a restart keeps today's spend. Redis does not store prices. In this section, "rate" means Engine requests per period.
  - For now its only goal is coordination of those critical keys and Engine-request rates. As the service grows, we can store the hot list of relevant Combinations here for further optimization.

### 8.4 Configuration

Read at boot from the environment. Defaults:

| Knob | Default |
| --- | --- |
| Cron Pause cap | 800 sends / 24h |
| Miss Pause cap | 200 sends / 24h |
| Refresh interval | 4 minutes |
| Relevancy | 30 minutes |
| Sync timeout | 2 seconds |
| Cron timeout | 10 seconds |
| Breaker threshold | 5 consecutive failures |
| Breaker cool-off | 5 minutes |
| Batch size | 36 |

The process refuses to boot when the two caps sum to more than 1,000. The caps and the interval are the knobs expected to move. The others live in the same config object so a later change is the same kind of edit.

### 8.5 Miss-path lock

Redis lock per Combination, taken only by the sync path. The winner asks the Engine client and records the outcome (the new Calculation, or the error code). Other misses already waiting block until that outcome appears, or until the 2-second sync timeout, and return the same result. A waiter that reaches the timeout without a shared outcome never called the Engine. That response is `lock_timeout`, and `Retry-After` is the sync timeout. The lock expires after 4 seconds, longer than the sync timeout, so a connect that stays open past 2 seconds does not lose the key, and a crashed winner does not stick. The cron never acquires it. A sweep and a miss may both send for the same Combination; they spend different budgets.

### 8.6 Request path (`GET /api/v1/pricing`)

1. Validate `period`, `hotel`, and `room` against the seeded Combinations. Invalid or blank parameters return the 400s above. They do not update `last_queried_at`.
2. Set `last_queried_at` to now.
3. If a Calculation has `expires_at` in the future, return 200 with the newest one. This happens before the lock, including while the breaker is open or the miss budget is spent.
4. Take the lock. The winner re-reads freshness and returns that Calculation when one is now current, without asking the client.
5. The winner asks the Engine client. The client checks the shared breaker and the miss Pause action, then either posts one triple or returns a failure. The miss path does not check the breaker, check the budget, or count the send.
   - An open breaker, including one that opens as the send starts, is `engine_unavailable`. Nothing is posted and the send is not counted. `Retry-After` is the remaining cool-off, read after this failure is known.
   - A spent miss budget is `budget_spent` from the client. That code is not an HTTP status. The miss path responds `rate_pending`. Nothing is posted. The allowance does not trickle back during the block.
   - Success is a list of rates. The miss path stores the integer for the matching triple. A list that does not contain that Combination is `engine_error`.
   - `engine_timeout` means the call went out and did not finish. `engine_error` means the call went out and did not yield a usable rate.
6. Waiters share that outcome. A waiter that reaches the sync timeout without a shared outcome never called the Engine. The response is `lock_timeout`. `Retry-After` is the sync timeout in seconds. Holding the lock does not by itself cause a POST.

### 8.7 Cron

Every refresh interval, default 4 minutes:

1. Load Combinations with `last_queried_at` inside the relevancy window (default 30 minutes). An empty set sends nothing. The client is not asked.
2. Otherwise ask the Engine client per batch of at most the batch size (default 36). At today's catalog that is one POST per tick, 360 sends a day, inside the default cron cap of 800. The client spends the cron Pause action and uses the breaker named `engine`. The sweep does not check the breaker, check the budget, or count the send. Each ask waits up to the cron timeout (default 10 seconds).
3. `engine_unavailable` or `budget_spent` stops the tick. Nothing is posted for a refusal, and the sweep does not count it. Combinations already stored on that tick stay stored.
4. Success stores each matched integer rate, including when the amount is unchanged. A shorter list of valid rates is still a success.
5. Another failure retries that batch once. That retry is its own client call. A send counts only when the client posts, including a timeout or an error response. The sync path does not retry. The HTTP client does not retry on its own.

### 8.8 Circuit breaker

[Stoplight](https://github.com/bolshakov/stoplight) with Redis as the data store, named `engine`. The Engine client runs every send through it. The miss path and the sweep do not check the light themselves. Both workloads increment the same failure count.

A failed send is a timeout, a connection error, a non-success HTTP status, or a body that is not a list of valid rates. Five consecutive failed sends open the light. A successful send resets the count. A timeout and an `engine_error` count the same. Cool-off is 5 minutes. While the light is open, the client posts nothing and does not spend a Pause action, including when the light opens as the send starts. Stoplight's own cool-off transition applies. We do not keep a second counter.

A request for one Combination whose rates name a different triple is `engine_error` for the whole call. A shorter list of valid rates is still a success, and the caller stores the entries it can match. One invalid entry fails the whole call. The client does not return the valid entries and drop the rest.

### 8.9 Engine request budgeting

[Pause](https://rubydoc.info/gems/pause/0.5.1) on Redis. `Pause.configure` is a singleton, so the two budgets (Cronjob and Service misses) are two `Pause::Action` classes with different scopes, not two Pause configurations.

Each action has one check: `period_seconds` 86400 and `block_ttl` 86400, and one global identifier. The cap is the token's, not a per-Combination cap. Tripping `max_allowed` blocks that action until `block_ttl` ends. The allowance does not trickle back during the block. Defaults are 800 (cron) and 200 (miss), from the config above.

The Engine client increments when a POST is sent, including a timeout or an error response, because the Engine counts requests it receives. An open breaker or a spent budget sends nothing and increments nothing. The miss path and the sweep do not count a send the client refused. A spent budget is `budget_spent` from the client. That code is not an HTTP status.

There is no traffic trace in the assignment. The miss cap is what stops a cold crawl from spending the day.

### 8.10 UTC

All timestamps are UTC. Timezone conversion is left to the client.

### 8.11 Pricing history

**Deferred for this release.** No sampling. When implemented, the history route returns stored rows newest first, default `limit` 1, maximum 100. Retention remains out of scope.

### 8.12 Failure handling, idempotency, and retries

- A fresh Calculation is served even when a later refresh fails.
- The only automatic retry is the cron's single extra POST of a failed batch. Each of those POSTs counts.
- Two successful sends for the same Combination insert two Calculations. The newest `calculated_at` inside the window is the one served.
- `rate_pending`, `engine_unavailable`, and `lock_timeout` are the responses that mean this request did not call the Engine. `engine_timeout` and `engine_error` mean it did.

## 9. Security, Privacy, and Compliance

- **Authentication and authorization.** The current-rate route requires no auth in this delivery. The deferred history route would also ship without auth until Authz is added. There are no inbound webhooks.
- **Engine token.** Read from the environment when the HTTP client is built. Not a literal in source. Hotel, room, and period allowlists come from the seeded `combinations` rows.
- **Budget abuse.** A client that asks for cold Combinations spends the miss cap, then receives `rate_pending`. It cannot spend the cron cap.
- **Audit.** `calculations` is the record of prices we accepted. No separate audit log in this delivery.
- **Compliance.** None identified for this delivery.

## 10. Testing Strategy

One Minitest command, run inside the app container: `docker compose exec interview-dev ./bin/rails test`. The suite does not start Puma or `bin/jobs`.

Unit tests cover one piece and stub the Engine client and Redis. Integration tests invoke the controller or the job in-process. The test database, Redis, and the HTTP client are real. WebMock intercepts the client before the network and is the only gem added for the suite. This run does not call `rate-api`: a live call spends the shared daily budget, and that container cannot be made to time out or fail.

The test database is SQLite at `storage/test.sqlite3`, loaded from `schema.rb`. Migrations stay within types and indexes SQLite and Postgres both accept. Seed rows are not part of `schema.rb`, so the migration and the tests share one catalog list and test setup inserts it. Examples create their own Calculations. No fixture files and no `factory_bot`.

Test and production use different Redis indexes. Setup flushes the test index. The suite runs as one worker so those tests do not share it.

`travel_to` moves `Time.now`. Pause and Stoplight follow that clock. A Redis TTL does not, so the miss lock is observed through its TTL or its blocked state. Tests do not sleep out a window.

The suite covers the behavior specified in this document. Tickets name the examples. A manual pass boots compose, requests a cold Combination from the live Engine, repeats that request to confirm a single send, and runs the job once.

## 11. Decisions / Assumptions

Resolved:

- Option B. Gaps in history are acceptable.
- Publish the newest Calculation immediately. `expires_at` is `calculated_at` plus 5 minutes.
- Fail the user completely only when nothing is stored and this request cannot obtain a Calculation.
- Prices live in Postgres. Redis holds Pause, Stoplight, and the miss lock.
- Retention is out of scope.
- History route (`GET /api/v1/pricing/history`) is deferred for this release; when built, it ships without auth, `limit` defaults to 1 and maxes at 100 (contract in §8).
- Two Pause actions, rolling 24h fuse, caps configurable, defaults 800 and 200. Boot fails if they sum past 1,000.
- Sweep every 4 minutes, configurable. Relevancy is 30 minutes.
- Miss lock is Redis and is not used by the cron.
- Sync timeout 2 seconds, cron timeout 10 seconds, one cron retry, no client retry.
- One shared Stoplight: 5 consecutive failures, 5 minutes of cool-off.
- `room` is a room type. 
- In-process Minitest. SQLite and a dedicated Redis index are real. WebMock replaces the Engine. One manual pass hits the live Engine. (section 10)

Deferred:

- Numeric SLOs (§5.4).
- Observability beyond what we add while writing the code.
- `GET /api/v1/pricing/history` (sections 5.1, 5.4, 8).