# 07: Shared breaker on the miss path

**What to build:** One Stoplight, stored in Redis, is shared by every workload that calls the Engine. This ticket wires it on the miss path. The cron will use the same light. A failed send is a timeout, a connection error, or a non-success HTTP status. Five consecutive failed sends open the light. A successful send resets the count. Cool-off is 5 minutes, using Stoplight's own cool-off transition. There is no second counter.

On a valid query the order is: stamp `last_queried_at`, return a fresh Calculation when one exists, then take the lock. The winner re-reads freshness and asks the Engine client. The client checks the light. An open breaker, including one that opens as the send starts, is `engine_unavailable` from that call. Nothing is posted and the miss Pause action is not incremented. A fresh Calculation is served while the light is open, before the lock. `engine_unavailable` is 503, message `The pricing model is temporarily unavailable, so no new rate was requested.` `Retry-After` is the remaining cool-off, read after this failure is known. `last_expired_rate` follows the same presence rule as `engine_timeout` and `engine_error`. The status and `Retry-After` stay the same whether or not it is present.

`rate_pending`, `engine_unavailable`, and `lock_timeout` mean this request did not call the Engine. `engine_timeout` and `engine_error` mean it did. Stoplight follows the application clock. Examples move time with `travel_to` and do not sleep out the cool-off.

An open breaker is `Result.failure` with `engine_unavailable`, the message above, and this request's `request_id`. The controller renders that `Failure` the same way as the other pricing errors. A send that goes out still branches on the Engine `Result`. Log a short-circuit with `Rails.logger`, including the Combination.

**Blocked by:** 06

**Status:** resolved

- [x] Five consecutive failed sends open the light. The next miss returns 503 `engine_unavailable` with message `The pricing model is temporarily unavailable, so no new rate was requested.`, and the Engine receives no POST.
- [x] `Retry-After` is the remaining cool-off. `last_expired_rate` is included when an older Calculation exists and omitted when none is stored. The status and `Retry-After` do not change with that field. `last_queried_at` is updated.
- [x] A fresh Calculation is still returned with 200 while the light is open.
- [x] A short-circuit does not increment the miss Pause action.
- [x] A successful send resets the failure count. After the cool-off, a miss sends again. Examples move time with `travel_to` and do not sleep out the cool-off.
- [x] Timeouts, connection errors, and non-success HTTP statuses all count as failed sends toward the same light.

## Comments

The shared breaker is `EngineBreaker`, one Stoplight named `engine` on the process Redis. Stoplight 5.8.3 is pinned because that release compares cool-off to `Time.now`, so `travel_to` moves it. A valid query still stamps `last_queried_at` and serves a fresh Calculation first. The Engine client, called inside the lock, returns `engine_unavailable` when the light is open and does not spend a miss token. A send that goes out still branches on the Engine `Result`: a failure counts, a success clears the count. `Retry-After` is the cool-off still left, from `PricingService#circuit_breaker_retry_after`, read after the failure is known. Client examples drive the real breaker. Miss-path examples stub the client. Controller examples stub the service and assert the 503, the header, and `last_expired_rate`.
