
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

| Term | Definition |
|---|---|
| Pricing Engine, or Engine | Aka `rate-api` , `Dynamic pricing`. Analyitical engine that performs the calculation to determine current rates |
| Pricing Service or Service | Aka `proxy`. The service that provides an API for FE clients to query for the current rates for a specific room + hotel + Period combination. | 
| Period | Aka. `Season` (Winter, Summer,..) | 
| (maybe) Accommodation | Specific Hotel + Room | 
| | | 

## 5. Requirements and Scope

Refactor and expand the service that acts as an intermediary to our dynamic pricing model. 
Provide an API spec FE clients can use to query this data.

This service will be responsible for providing rates to our users while respecting the operational constraints of the expensive model behind it.


### 5.1 Functional requirements / supported use cases

- As a user, I can query for the current rates of a specific room in given hotel for a particular `Period`.
- As a user, the rate for a hotel + room + period should remain the same during a ~5 minute window
- As an internal user, I can query historical rate data for a given hotel + room + period.


### 5.2 Non-functional requirements

#### Throughput & Scale 

The Service must acommodate at least 10k RPD without violating the max 1k RPD of the Pricing Engine. 

(What about growth? Data retention? - A query every 5 minutes is 288 / day for each entry. With 36 entries that's 10k rows per day.)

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

## 6. Success Metrics and SLOs (TBD)

(TBD - Latency and Availability SLOs )

## 7. High-Level Design

The Service will not only act as a simple 'proxy' to the Engine, but will store computed rates in its database, so that we can:
- provide users with the most up-to-date rates 
- track the historical price variation

## Alternatives Considered

(Mainly around querying from the Engine)

### Option A - Background Fetching for all

We implement a background job (cronjob) to make batch requests to the Engine for all rooms, refreshing the data once every 5 minutes.


| Pros    | Cons    |
| --- | --- |
| + Fault tolerant. We can Run the job with some leeway before the 5 minute window expires. Any transient failures from the Engine can be retried immediately afterwards   |  - As the number of rooms grows, the Engine could become saturated as we recalculate rates for all hotels, causing increased costs  |
| + Takes full advantage of the Batch capability of the `rate-api`    |  - Somewhat naively assumes all rooms and hotels have equal relevancy.   |
|     |     |

- **Decision**: TBD

### Option B - Background Fetching for most relevant

A variant of option A, where we keep track of the most relevant rooms and only include those in the job's request - to avoid wasted computations for rooms that are not being actively queried by users.

If a user queries for a room that the service does not have fresh data on, it then performs a synchronous call to the Engine service. The room is now considered relevant and it is included in the next runs of the job.

(could fail. But we should still store that attempt, so it is clear the room is relevant now) 

(Room relevancy could be most recently queried by customers)

| Pros    | Cons    |
| --- | --- |
| + Decreases potentially wasted computations    | - In an edge case The synchronous calls made in the "miss" scenario could consume the Engine's Rate limit |
| + Flexible, as we can tune what constitutes a "relevant" room, adding filters or limits to the runs the job makes.    |     |

- **Decision**: TBD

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
- What are the limitations of the Rate Engine batch API - max page size? 
  - Confirmed by manual testing that we can query the 36 room combinations in a single request. Worst case we have a page size of 36.
- Can we move forward with a SQLite database for storage in this implementation? Or should we also provision a more robust DB (e.g. Postgres) for the delivery?
- Are there any majort traffic spikes from users during the day? Or is the 10 thousand requests more or less evenly distributed ?
- How do we handle errors when fetching rates for a request? Do we return any previously calculated rate (if available) ?
- Can we assume the `rate-api` service does *not* store historical data ? I.e. 

## 18. Appendix