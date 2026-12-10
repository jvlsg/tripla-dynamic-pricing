# Pricing service

The spec is the [pricing service design doc](../../pricing-service-design-doc.md). Where [code-layout.md](../../code-layout.md) disagrees with it, the design doc wins.

Tickets in `issues/` are worked one at a time, in numeric order. Each file's `Blocked by` line lists the tickets that gate it.

## Milestones

1. `GET /api/v1/pricing`, with a synchronous Engine call on a miss — tickets 01–07, including 04.1
2. Cron sweep of relevant Combinations — tickets 08–09

`GET /api/v1/pricing/history` is **out of scope for this release** (design doc §5.4). The intended contract stays in the design doc (§8) for a later ticket; former ticket 10 was removed from this tracker.

## Tickets

| # | Title | Blocked by |
| --- | --- | --- |
| 01 | Boot configuration, Postgres, and Redis | None |
| 02 | Combinations, Calculations, and the test harness | 01 |
| 3.1 | Structured logging | None |
| 3.2 | Result | None |
| 03 | Engine client | 01, 3.1, 3.2 |
| 04 | Serve a fresh Calculation | 02, 03, 3.1, 3.2 |
| 04.1 | Sync and store on a miss | 04 |
| 05 | Miss-path lock | 04.1 |
| 06 | Miss Pause cap | 05 |
| 07 | Shared breaker on the miss path | 06 |
| 08 | Cron process and schedule | 07 |
| 09 | Sweep relevant Combinations | 08 |

Tickets 08–09 wait on the previous milestone so the work stays in that order. The cron process needs the booted stack.
