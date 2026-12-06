# 10: History for one Combination

**What to build:** `GET /api/v1/pricing/history` returns the stored Calculations for one Combination, newest first, and ships with no authentication. It does not call the Engine and does not change `last_queried_at`.

Required query parameters are `period`, `hotel`, and `room`. Optional: `from` (inclusive) and `to` (exclusive) on `calculated_at`, `limit` (default 1, maximum 100), and `cursor`. Rows are ordered by `calculated_at` descending, with row id as the tie-break, so further pages move toward older rows. A Calculation stored while a client is paging does not shift a page the client already holds a cursor for. `next_cursor` is present when another page exists and absent on the last page. The client sends it back unchanged with the same `period`, `hotel`, `room`, `from`, `to`, and `limit`. A row is `rate` and `calculated_at`. `expires_at` stays on the current-rate response. An empty window returns an empty `calculations` array and no `next_cursor`.

`from` and `to` are ISO-8601 timestamps, interpreted as instants. Parameter errors for `period`, `hotel`, and `room` are the same 400s as `GET /api/v1/pricing`. A `from` or `to` that does not parse returns 400 `invalid_parameter`, and the message names the field: `Invalid from. Must be an ISO-8601 timestamp.` `from` is checked before `to`. When `from` is not before `to`, the message is `Invalid from. Must be earlier than to.` A `limit` outside 1–100 returns `Invalid limit. Must be between 1 and 100.` A cursor that does not parse, or that is reused with different `period`, `hotel`, `room`, `from`, `to`, or `limit`, returns `Invalid cursor.`

Errors use the same `error` object (`code`, `message`, `request_id`). This route has no `last_expired_rate`.

This ticket waits on the sweep so history ships after the cron. The route reads Calculations that are already stored and uses the error envelope from the pricing path.

Parameter errors are `Result.failure` values. `period`, `hotel`, and `room` use the same codes and messages as `GET /api/v1/pricing`. `from`, `to`, `limit`, and `cursor` use this ticket's messages. A page of rows is `Result.success`. The controller branches on the `Result` and renders `error.request_id` from the `Failure`. Log the read with `Rails.logger`, including the Combination, `limit`, and whether a cursor was sent. This route does not call the Engine.

**Blocked by:** 09

**Status:** ready-for-agent

- [ ] A request returns stored Calculations for that Combination newest first (`calculated_at` descending, row id as the tie-break). Each row is `rate` and `calculated_at`. `limit` defaults to 1 and rejects values outside 1–100 with `Invalid limit. Must be between 1 and 100.`
- [ ] `from` is inclusive and `to` is exclusive on `calculated_at`. An empty window returns an empty `calculations` array and no `next_cursor`.
- [ ] `next_cursor` is present when another page of older rows exists, and absent on the last page. Sending it back with the same `period`, `hotel`, `room`, `from`, `to`, and `limit` returns the following page. A newer Calculation stored after the cursor was issued leaves that next page unchanged.
- [ ] A `from` or `to` that does not parse returns 400 `invalid_parameter`, naming the field (`Invalid from. Must be an ISO-8601 timestamp.`). `from` is checked before `to`. When `from` is not before `to`, the message is `Invalid from. Must be earlier than to.`
- [ ] A cursor that does not parse, or that is sent with a different `period`, `hotel`, `room`, `from`, `to`, or `limit`, returns `Invalid cursor.`
- [ ] Parameter errors for `period`, `hotel`, and `room` match `GET /api/v1/pricing`. Every error has `error.code`, `error.message`, and `error.request_id`, and the body has no `last_expired_rate`.
- [ ] The request does not call the Engine and does not change `last_queried_at`.
