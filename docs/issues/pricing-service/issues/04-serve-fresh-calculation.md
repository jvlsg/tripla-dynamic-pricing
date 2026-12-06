# 04: Serve a fresh Calculation

**What to build:** `GET /api/v1/pricing` with `period`, `hotel`, and `room` either rejects the query or returns the Combination's current Calculation. The current Calculation is `Combination#current_calculation`: the newest row whose `expires_at` is strictly after now, and the later row when `calculated_at` ties. That rule stays in the model from ticket 02. This ticket does not call the Engine. A valid query with no current Calculation is ticket 04.1.

Validation uses the seeded Combinations through the catalog check from ticket 03. A missing or blank `period`, `hotel`, or `room` returns 400 `missing_parameter` with message `Missing required parameters: period, hotel, and room.` A present value outside the seeded allowlist returns 400 `invalid_parameter`. The message uses the validation functions already implemented. When more than one field is invalid, the message names period, then hotel, then room. Those 400s do not change `last_queried_at` and omit `last_expired_rate`.

Every valid query sets `last_queried_at` to now before the freshness read. When a current Calculation exists, the response is 200 with `rate`, `calculated_at`, and `expires_at` for that row, and the Engine receives no POST. A row whose `expires_at` equals now is not served. Examples cover an invalid query or a query that already has a fresh Calculation. Do not add a miss response in this ticket.

Every non-200 body has `error.code`, `error.message`, and `error.request_id`. The message is written by this Service. Two requests receive different request ids.

The catalog check and the fresh read return the shared `Result` from ticket 3.2. A missing or blank parameter is `Result.failure` with `missing_parameter`. An allowlist miss is the `invalid_parameter` `Failure` from `CatalogClient`. A current Calculation is `Result.success` holding that Calculation. The controller branches on the `Result` and, for a `Failure`, renders `error.code`, `error.message`, and `error.request_id` from that object. The layer that builds the `Failure` sets `request_id` from the request it is serving. Log the outcome with `Rails.logger` as a message plus fields (`period`, `hotel`, `room`, and `code` when the `Result` is a failure).

**Blocked by:** 02, 03, 3.1, 3.2

**Status:** ready-for-agent

- [ ] A request missing any of `period`, `hotel`, or `room`, or sending one of them blank, returns 400 `missing_parameter` with message `Missing required parameters: period, hotel, and room.` and does not change `last_queried_at`.
- [ ] A present value outside the seeded allowlist returns 400 `invalid_parameter` with the field's allowlist message (`Invalid period. Must be one of: Summer, Autumn, Winter, Spring.`, and the hotel and room messages listing the seeded names). When more than one field is invalid, the message names period, then hotel, then room. `last_queried_at` stays unchanged.
- [ ] A valid query sets that Combination's `last_queried_at` to the current UTC time before the freshness read. When a current Calculation exists, the response is 200 with `rate`, `calculated_at`, and `expires_at` for that row, and the Engine receives no POST. A row whose `expires_at` equals now is not served.
- [ ] Every non-200 body has `error.code`, `error.message`, and `error.request_id`. Two requests receive different request ids. `missing_parameter` and `invalid_parameter` omit `last_expired_rate`.
