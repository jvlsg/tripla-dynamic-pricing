# 05: Miss-path lock

**What to build:** Concurrent sync misses for one Combination share one Redis lock, taken only by the sync path. The winner sends one POST and records the outcome: the new Calculation, or the error code. Other misses already waiting block until that outcome appears, or until the 2-second sync timeout, and return the same result. A waiter that hits the timeout does not send its own POST. The lock expires after 2 seconds, so a crashed winner does not stick. A different Combination uses a different lock. A request that finds a fresh Calculation returns without taking the lock.

The miss cap and the breaker wrap this path in the following tickets. This ticket collapses concurrent sends into one. Examples observe the lock through its TTL or its blocked state. A Redis TTL does not follow `travel_to`. Examples do not sleep out the window.

The winner records a `Result.success` (the new Calculation) or the `Failure`'s `code` and `message`. A waiter does not reuse that object. The layer that answers the waiter builds a new `Result.failure` with the stored code, the stored message, and the waiting request's `request_id`. Log a joined wait and the shared outcome with `Rails.logger`, including the Combination and the `code`.

**Blocked by:** 04.1

**Status:** ready-for-agent

- [ ] Two overlapping misses for one Combination produce one Engine POST and the same response.
- [ ] A waiter that reaches the sync timeout receives `engine_timeout` and does not send its own POST.
- [ ] The lock expires after 2 seconds. Examples observe that through the key's TTL or its blocked state, and do not sleep out the window.
- [ ] Two Combinations can miss at the same time, and each sends once.
- [ ] A request that finds a fresh Calculation does not take the lock.
