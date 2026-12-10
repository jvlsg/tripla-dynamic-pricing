# Dynamic pricing

## On nomenclature
- Combination = Triple of hotel, room and period
- Calculation = Rate for the combination
- Engine = The `rate-api` 

## Overview

The solution's architecture hinges on two core workloads:

- The Service for `GET /api/v1/pricing`
- And a Cronjob

Each request made to `pricing` is checked against the database of stored Calculations. If a fresh one is stored, we return that and if not, we query synchronously the Engine for one.

The Cronjob refreshes the list of the recently relevant Combinations and makes batch calls to the Engine in order to acquire the most up-to-date Calculations.

Each workload has a pre-configured cap of requests it can make to the Engine daily, and that cap can't pass 1k

A Redis instance is used to store the count of requests made by each workload, and also to store a lock used by the Service

## Detailed design

The [design document](/docs/pricing-service-design-doc.md) goes into further detail of the design, assumptions, iterations, breaking points and possible future expansions.

## Code Layout

See [this file](/docs/code-layout.md)

## How to run

```bash
./up.sh # builds and starts the base stack. The API listens on port 3000. 
./down.sh #stops the stack and deletes the Postgres and Redis volumes.
```


```bash
curl 'http://localhost:3000/api/v1/pricing?period=Summer&hotel=FloatingPointResort&room=SingletonRoom'
```

### Setting up Admin UIs

For convenience, you can spin up optional Adminer (`http://localhost:8081`) and Redis Commander (`http://localhost:8082`) containers with:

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
