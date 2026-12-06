# 02: Combinations, Calculations, and the test harness

**What to build:** The catalog of 36 Combinations can be loaded, and a Calculation can be stored against one of them. The catalog is every Period × hotel × room type: periods `Summer`, `Autumn`, `Winter`, `Spring`; hotels `FloatingPointResort`, `GitawayHotel`, `RecursionRetreat`; room types `SingletonRoom`, `BooleanTwin`, `RestfulKing`. Those period values are stored as those strings.

A Combination has `hotel`, `room`, `period`, and `last_queried_at`. `last_queried_at` is UTC and null until a valid pricing query. Combinations are unique on `(hotel, room, period)`.

A Calculation belongs to one Combination and stores `rate` (the price string, kept as the Engine sent it), `calculated_at` (UTC), and `expires_at` (`calculated_at` plus 5 minutes). Calculations are indexed on `(combination_id, calculated_at)`. The current rate is the newest row whose `expires_at` is still in the future. Every accepted rate is its own row.

Dev seed and the tests share one catalog list. Seed is idempotent. The schema dump does not contain the seed rows. Migrations stay within types and indexes SQLite and Postgres both accept.

The suite's harness inserts that catalog during setup, flushes the test Redis index, and runs as one worker. Test and the running Service use different Redis indexes. Integration examples use the real test database, the real test Redis, and the real HTTP client. WebMock intercepts the client before the network and is the only test-only dependency the suite adds. A unit example may stub the Engine client and Redis. Examples create their own Calculations. There are no fixture files and no factory library. The suite does not call the live Engine.

**Blocked by:** 01

**Status:** resolved

- [x] Setup inserts the 36 Combinations from the shared catalog list. Running seed again leaves those 36 rows, and the schema dump does not contain them.
- [x] A new Combination starts with `last_queried_at` null. A second row with the same hotel, room, and period is rejected.
- [x] A Calculation stores the rate string, `calculated_at`, and `expires_at` equal to `calculated_at` plus 5 minutes, and rows are indexed by combination and `calculated_at`.
- [x] Migrations apply on both SQLite and Postgres.
- [x] Test setup flushes the test Redis index, the suite runs as one worker, and WebMock is the HTTP interceptor. The suite adds no other test-only dependency.

## Comments

The 36 triples live in `Combination::Catalog`. `db/seeds.rb` and test setup both insert that list, and seeding again leaves the existing 36 rows alone. `schema.rb` has the tables and indexes only. A `Calculation` keeps `rate` as a string and sets `expires_at` to `calculated_at` plus 5 minutes; the current rate is the newest row still inside that window. The suite flushes Redis index 1, runs as one worker, and adds WebMock as its only test-only gem. The migration example applies the same migration on a fresh SQLite file and a throwaway Postgres database.
