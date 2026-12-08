# 09: Sweep relevant Combinations

**What to build:** Each cron tick refreshes the Combinations a user asked about recently, through the shared Engine budget and the shared breaker.

The job loads Combinations whose `last_queried_at` falls inside the relevancy window (default 30 minutes). A null `last_queried_at`, or one older than the window, is left out. An empty set sends nothing and does not ask the client. An open breaker is `engine_unavailable` from the client: the tick stops, nothing is posted, and the cron Pause action is not incremented. Otherwise the set is sent in POSTs of at most the batch size (default 36). At today's catalog, one full relevant set is one POST per tick. Each POST uses the cron timeout (default 10 seconds).

The cron budget is a second Pause action under the same Pause configuration, with its own scope: `period_seconds` 86400, `block_ttl` 86400, one global identifier, and the cron cap from configuration (default 800). Before each POST the Engine client checks that action. When it is blocked, the client returns `budget_spent` and the tick stops. The sweep does not count a send the client refused. Combinations already stored on that tick stay stored. A send counts when the POST goes out, including a timeout or an error response. The allowance does not trickle back during the block.

Each price in a successful body becomes a Calculation, including when the rate string is unchanged. A failed batch is sent once more. That retry is its own send and counts against the cron cap and the shared breaker. Successes from other batches are kept. The HTTP client does not retry on its own, and the sync path still does not retry. A failed tick leaves a Calculation that is still fresh in place for readers.

The job never takes the miss lock. A sweep and a miss may both send for the same Combination, and they spend different budgets. Two stored rows follow the pricing rule: the newest `calculated_at` still inside the window is the one served. Cron failures and successes update the same Stoplight as the miss path. A short-circuit sends nothing and increments nothing.

After a successful sweep, `GET /api/v1/pricing` for that Combination returns the stored Calculation and does not call the Engine.

Pause and Stoplight follow the application clock. Examples move time with `travel_to` and do not sleep out a window. The suite does not call the live Engine.

One manual pass, outside the suite, boots the stack, requests a cold Combination from the live Engine, repeats that request to confirm a single send, and runs the job once. A live call spends the shared daily budget.

Each POST uses the Engine client's `Result` with `request_id: nil`. Branch on that `Result` per batch: success stores the Calculations, and a `Failure` counts toward the shared breaker and may be retried once. Log the tick with `Rails.logger`: the relevant count, whether the breaker or the cron cap stopped the tick, and each batch's `code` when it failed. The client still logs the Engine HTTP status.

**Blocked by:** 08

**Status:** ready-for-agent

- [ ] A Combination whose `last_queried_at` is inside the relevancy window is sent. One never queried, or last queried outside the window, is not. An empty set sends nothing.
- [ ] A relevant set larger than the configured batch size is split into POSTs of at most that size. Each POST counts as its own send when it goes out, and uses the cron timeout.
- [ ] Each price in a successful body is stored as a Calculation, including when the rate string matches the previous row. A following `GET /api/v1/pricing` for that Combination returns the new Calculation and does not call the Engine.
- [ ] A failed batch is sent once more. The retry counts against the cron cap and the shared breaker. A successful batch on the same tick stays stored. A failed tick leaves a still-fresh Calculation available to readers.
- [ ] When the cron Pause action is blocked, the tick sends no further POST. The block lasts 24h and the allowance does not trickle back. Miss-path sends still count only against the miss action.
- [ ] An open breaker sends nothing and does not increment the cron Pause action. A failed cron send counts toward the same light the miss path uses, and a successful cron send resets it.
- [ ] The job does not take the miss lock. A sweep and a miss may both store a Calculation for the same Combination.
- [ ] Manual pass, outside the suite: boot the stack, request a cold Combination from the live Engine, repeat it and confirm a single send, then run the job once.
