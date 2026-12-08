# 05: Miss-path lock

**What to build:** Concurrent sync misses for one Combination share one Redis lock, taken only by the sync path. The winner sends one POST and records the outcome: the new Calculation, or the error code. Other misses already waiting block until that outcome appears, or until the 2-second sync timeout, and return the same result. A waiter that hits the timeout does not send its own POST. That response is 504 `lock_timeout`, message `This room is already being priced, and that attempt did not finish in time.` It is not `engine_timeout`: the waiter never called the Engine. The lock expires after 2 seconds, so a crashed winner does not stick. A different Combination uses a different lock. A request that finds a fresh Calculation returns without taking the lock.

The miss cap and the breaker wrap this path in the following tickets. This ticket collapses concurrent sends into one. Examples observe the lock through its TTL or its blocked state. A Redis TTL does not follow `travel_to`. Examples do not sleep out the window.

The winner records a `Result.success` (the new Calculation) or the `Failure`'s `code` and `message`. A waiter does not reuse that object. The layer that answers the waiter builds a new `Result.failure` with the stored code, the stored message, and the waiting request's `request_id`. Log a joined wait and the shared outcome with `Rails.logger`, including the Combination and the `code`.

**Blocked by:** 04.1

**Status:** resolved

- [x] Two overlapping misses for one Combination produce one Engine POST and the same response.
- [x] A waiter that reaches the sync timeout receives 504 `lock_timeout`, message `This room is already being priced, and that attempt did not finish in time.`, and does not send its own POST. `engine_timeout` remains the code for a call that went out and did not finish.
- [x] The lock expires after 2 seconds. Examples observe that through the key's TTL or its blocked state, and do not sleep out the window.
- [x] Two Combinations can miss at the same time, and each sends once.
- [x] A request that finds a fresh Calculation does not take the lock.

## Comments

Concurrent sync misses for one Combination share a Redis lock keyed by that Combination, with a TTL of the sync timeout (2 seconds). The winner sends one POST and records the outcome: the new Calculation's id, or the failure `code` and `message`. A waiter builds a new `Result` from that record — a success reloads the Calculation, a failure uses the stored code and message with the waiting request's `request_id` — or gets `lock_timeout` if the sync timeout passes first, and does not send. `engine_timeout` is not that waiter's code. The winner releases the lock when it finishes; the TTL is what clears a crashed winner. A fresh Calculation returns before the lock is taken. A joined wait is `Rails.logger.info("joined pricing miss", period:, hotel:, room:, code:)` when the shared outcome is a failure.
