# 06: Miss Pause cap

**What to build:** The miss half of the Engine request budget is enforced on the sync path. Pause runs on Redis as one configuration. The miss budget is one Pause action: `period_seconds` 86400, `block_ttl` 86400, one global identifier, and the miss cap from configuration (default 200). The cap is the token's, for every Combination together. Tripping `max_allowed` blocks that action until `block_ttl` ends. The allowance does not trickle back during the block.

On a valid query the order is: stamp `last_queried_at`, return a fresh Calculation when one exists, then if the miss action is blocked return `rate_pending` and send nothing, otherwise take the miss lock. The winner checks the miss budget again, sends one triple, and counts the send when the POST goes out. A timeout or an error response counts, because the Engine counts requests it receives. A breaker short-circuit is a later ticket and counts nothing. Concurrent misses count one send. A request that never sends does not increment the action.

`rate_pending` is 503, message `No current rate for this room yet. It is queued for the next refresh.` `Retry-After` is the seconds until the next sweep, from the configured refresh interval: a positive integer number of seconds, at most that interval. `last_expired_rate` is present when an older Calculation exists and absent otherwise. The status and `Retry-After` stay the same whether or not `last_expired_rate` is present. A request that receives `rate_pending` has still stamped `last_queried_at`. A fresh Calculation is still 200 when the cap is already spent. `missing_parameter` and `invalid_parameter` still omit `last_expired_rate`.

Pause follows the application clock. Examples move time with `travel_to` and do not sleep out the block.

A blocked miss is `Result.failure` with `rate_pending`, the message above, and this request's `request_id`. The controller renders that `Failure` the same way as the other pricing errors. A send that goes out still branches on the Engine `Result` from ticket 04.1. Log a blocked send with `Rails.logger`, including the Combination.

**Blocked by:** 05

**Status:** resolved

- [x] A send on the miss path increments the miss Pause action, including a timeout or a non-success response. A request that does not send leaves the count unchanged.
- [x] Once the miss cap is spent, the response is 503 `rate_pending` with message `No current rate for this room yet. It is queued for the next refresh.`, `Retry-After` is a positive number of seconds no greater than the configured refresh interval, and the Engine receives no POST.
- [x] `rate_pending` includes `last_expired_rate` when an older Calculation exists, and omits it when none is stored. The status and `Retry-After` are the same in both cases. The Combination's `last_queried_at` is updated.
- [x] A fresh Calculation is still returned with 200 when the miss cap is already spent.
- [x] Overlapping misses for one Combination count a single send. The winner checks the cap again under the lock.
- [x] After the action blocks, further miss sends stay blocked until the 24h block ends. The allowance does not trickle back during the block. Examples move time with `travel_to` and do not sleep out the block.

## Comments

The miss budget is `CalculationMissRateLimiter`, one Pause action on the shared Redis configuration: scope `miss`, identifier `global`, a 24h period, and a 24h block. The cap is `MISS_PAUSE_CAP` (default 200). A valid query stamps `last_queried_at`, serves a fresh Calculation when one exists, and otherwise returns 503 `rate_pending` when that action is blocked. The winner checks again under the miss lock, then counts the POST when it goes out, including a timeout or a non-success response. `Retry-After` is the seconds until the next refresh boundary. Examples trip a smaller cap than 200 and move the block with `travel_to`.
