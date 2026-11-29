## 1. Summary

Engineering desing for the pricing service 

## 2. Related Documents

See [../README.md](../README.md)

## 3. Context and Motivation

### 3.1 Background

At Tripla, we use a dynamic pricing model for hotel rooms. Instead of static, unchanging rates, our model uses a real-time algorithm to adjust prices based on market demand and other data signals. This helps us maximize both revenue and occupancy.

Our Data and AI team built the `Pricing Engine` a powerful model to handle this, but its inference process is computationally expensive to run. To make this product more cost-effective, we analyzed the model's output and found that a calculated room rate remains effective for up to 5 minutes.

### 3.2 Problem

- `Pricing Engine` runs are expensive, and it has a hard rate limit of 1k requests / day. The current implementation calls it for all requests, and we expect +10k requests / day. 
- The current implementation is immature in terms of observability and fault tolerance. 
- Pricing data is not stored, and we loose all historical information

## 4. Glossary

| Term                        | Definition                                                                                                                                    |
| --------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------- |
| Pricing Engine, or Engine   | Aka `rate-api` , `Dynamic pricing`. Analyitical engine that performs the Calculation to determine current rates                               |
| Pricing Service, or Service | Aka `proxy`. The service that provides an API for FE clients to query for the current rates for a specific room + hotel + Period combination. |
| Period                      | Aka. `Season` (Winter, Summer,..)                                                                                                             |
| Combination                 | One `(period, hotel, room)`. Hotel + room + Period.                                                                                           |
| Calculation                 | The rate calculated by the Engine for a given Combination                                                                                     |
|                             |                                                                                                                                               |

## 5. Requirements and Scope

Refactor and expand the service that acts as an intermediary to our dynamic pricing model. 
Provide an API spec FE clients can use to query this data.

This service will be responsible for providing rates to our users while respecting the operational constraints of the expensive model behind it.

### 5.1 Functional requirements / supported use cases

- As a user, I can query for the current rates of a specific room in given hotel for a particular `Period`.
- As a user, the rate for a hotel + room + period should remain the same during a ~5 minute window
- As an internal user, I can query historical rate data for a given hotel + room + period.

### 5.2 Non-functional requirements

#### Freshness

We want the service to give customers the most the most up to date rates within the 5 minute freshness window.

#### Throughput & Budget

The Service must acommodate at least 10k RPD without violating the max 1k RPD of the Pricing Engine. 

#### Scalability

The initial data set is of 36 rooms. Our design MUST be robust enough to handle a growth in scale up to 100x (exact Number TBD).

#### Hardcoded data

The service currently has hardcoded data throughout its code (RATE_API_TOKEN, hotel and room names, etc). We MUST take steps to compartimentalize these references so the core code is sufficiently decoupled from hardcoded data, and migration to production is trivial.

#### Error Handling

If the Engine fails during a run, the error must be gracefully handled by the service and not fail the user's request outright.

The API the pricing Service provides to customers should gracefully handle errors (timeouts, etc) from the Engine - returning descriptive error messages.

### 5.3 Prior decisions and fixed constraints

- 1k RPD rate limit of the Engine
- Engine service API

### 5.4 Out of scope

- Managing (Adding, Removing) hotels and rooms. The Engine's `rate-api` currently depends on the existing (hardcoded) values.
- (TBC) Setting up retention policies for Historical data fetched

## 6. Success Metrics and SLOs (TBD)

(TBD - Latency and Availability SLOs )

## 7. High-Level Design

The Service will not only act as a simple 'proxy' to the Engine, but will store computed rates in its database, so that we can:

- provide users with the most up-to-date rates 
- track the historical price variation (TBD if full history is a strong requirement or not)

## Alternatives Considered

How the Service decides when to call the Engine. Storage, the 5-minute validity rule, and the user-facing error contract are shared. The options differ in which combinations get fetched, and whether a user request ever waits on the Engine.

### Request Budgeting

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

### Shared baseline

Every option below does the following.

- Persist each successful Engine Calculation (combination, rate, observed_at). The current rate is the latest Calculation still inside 5 minutes. Older Calculations stay as history.
- Serve reads from any number of web processes. A call to the Engine takes a lock those processes share, so two instances cannot pay twice for the same refresh.
- On repeated Engine failures, a **Circuit breaker** stops further calls until a cooldown passes. A down Engine must not be able to consume the day's budget.

One policy is still open and changes the refresher's deadline. Either the rate we publish is held for the rest of its 5-minute window (a newer Calculation is stored, and becomes the served rate only when that window ends), or the newest Calculation inside the window replaces it immediately. A held window means the next Calculation has to be ready before the current one expires. The fetch options work with either answer.

### Option A - Background Fetching for all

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

- **Decision**: TBD

### Option B - Background Fetching for most relevant

A variant of option A, where we keep track of the most relevant Combination and only include those in the job's request - to avoid wasted computations for rooms that are not being actively queried by users.

If a user queries for a Combination that the service does not have fresh data on, we mark the Combination as relevant and attempt to retrieve its current rate via a synchronous call to the Engine service. An aggressive timeout limit will be enforced to avoid slow calls from the Engine from deteriorating UX. These sync requests will use a **Shared lock**, so two users asking for the same Combination at once only cost one Engine call. 

The 1k RPD budget is split in two: a floor for the cronjob, a ceiling for misses. Past the ceiling, we return descriptive error, and the job picks the Combination up next run - this avoids the issue of a crawl of cold Combinations from fully draining the daily limit.

Relevancy could be most recently queried by customers. Keep them relevant for a few windows. As a result, we'll only have a price history for Combinations that were relevant.

| Pros                                                                                                                                     | Cons                                                                                                                                  |
| ---------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------- |
| + Flexible and more scalable - as we can tune relevancy criteria, allowing the system to operate further as the Combination space grows. | - More operation overhead as configurations - relevancy criteria, equest budget split between job and service - need to be optimized. |
| + Decreases potentially wasted computations, optimizing costs.                                                                           | - History has gaps. We only recorded Combinations someone asked for.                                                                  |
| + Can be marshelled into Option D with minimal changes.                                                                                  | - The miss is synchronous. That user waits, and if the Engine fails, that request fails.                                              |
|                                                                                                                                          |                                                                                                                                       |

- **Decision**: TBD

### Option C - On-demand single-flight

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

### Option D - Fetching most relevant with limited sweeps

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

- **Decision**: TBD

### How the options relate

They are one design with the knobs turned differently.

- Option C fetches a single combination at the moment a read finds it stale, on the request path.
- Option B keeps refreshing a remembered set through intervals where no read arrives, and uses Option C's synchronous call when a member of that set has gone stale.
- Option A is Option B with the remembered set equal to the whole catalog, so the synchronous path stays unused.
- Option D is the admission rule for the set produced by A, B once that set is larger than the calls left in the day.

---

## 8. Detailed Design (TBD)

Organize by component or by flow, whichever makes dependencies clearest. For each
part, describe the behavior first and the code-level shape second.

### 8.1 Components and services affected

One subsection per system touched, stating what changes and who owns it.

### 8.2 Data model and storage

New or changed tables, schemas, indexes, and retention. Show the schema and a
populated example row. State the idempotency / uniqueness key explicitly.

### 8.3 Interfaces and contracts

New or changed APIs, RPCs, events, and message schemas. Include field-level comments
and mark required fields. No `// TBD` in an approved doc.

### 8.4 Key flows and state transitions

Step-by-step walkthroughs of the important paths, including the unhappy ones. Where
an entity moves through statuses, show the state machine and who transitions it.

### 8.5 Failure handling, idempotency, and retries

For each external call and async hop: what happens on timeout, duplicate delivery,
partial failure, and out-of-order events. Name the idempotency key and the retry
mechanism.

### 8.6 (Optional) Manual and operational flows

Any step that requires a human (support, ops, on-call). Use when the design has
a manual step, and say whether it is temporary.

## 10. Security, Privacy, and Compliance (TBD)

- **Authentication and authorization**: who or what can call each new interface;
how inbound webhooks or callbacks are verified.
- **Data handling**: what personal or sensitive data is created, moved, stored, or
sent to third parties; retention and deletion.
- **Threat considerations**: injection, tampering, replay, privilege escalation, and
the mitigation for each that applies.
- **Audit**: which actions must be auditable and where the audit trail lives.
- **Compliance**: any regulatory obligation this design satisfies or creates.

## 11. Observability and Operational Readiness (TBD)

> Rationale: designs without monitoring, alerting, or on-call guidance leave the
> first signal of failure to be a customer report rather than an alert.

- **Metrics and dashboards**: what is emitted and where to look.
- **Alerts**: conditions, thresholds, and the owning rotation.
- **Runbook**: what on-call does for each alert; link to the runbook once written.
- **Third-party reliability**: expected failure modes of external dependencies and
how the system degrades.

## 12. Testing Strategy (TBD)

> Rationale: describing test cases up front surfaces implementation gaps (e.g. a
> simulation path that doesn't match production behavior) before code is written,
> not after.

Unit, integration, and end-to-end coverage by area; specific edge cases (empty
inputs, duplicates, fallbacks, backward-compatibility of persisted data); and how
parity between environments or between simulated and real paths will be verified.

## 16. Open Questions

- This initial implementation has the Rooms as a enum of three values - SingletonRoom, BooleanTwin, RestfulKing - and all accommodations are the cartesian product of `hotels x rooms`. In the production systems, does `room` represent a room **type**  based on characteristics (e.g. single bed, etc.) instead of a **specific** room on a specific hotel (e.g. `Room 237 of RecursionRetreat`) ?
- What are the limitations of the Rate Engine batch API ? Specifically,
  - The max batch size for a single request? 
    - Confirmed by manual testing that we can query the 36 room combinations in a single request. Worst case we have a page size of 36.
  - Latency info , if available
- Can we assume the `rate-api` does not store historical rates? If not, should this Service attempt to keep a **complete** history of rates ? Or would it be acceptable to have some gaps in the price history for a room + hotel + period ? 
  - And would it be acceptable to leave historical data retention out of scope for this delivery?
- Are there any majort traffic spikes from users during the day? Or is the 10 thousand requests more or less evenly distributed ?
- Is there any requirement to use a more robust DB (e.g. Postgres) for this delivery, or would using SQLite be acceptable ?
- In the case of a `rate-api` outage, should the Pricing service return previously calculated rates (if available) to users ? Or just return them an error?
- If we obtain new rates before the current 5 minute window expires, can we cut over to the new values immediately, or should we wait the whoie 5 minutes ?

---

## 18. Appendix