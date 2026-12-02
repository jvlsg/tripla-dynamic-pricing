# 03: Engine client

**What to build:** The Service can ask the Engine for one Combination or several in one call. The POST body is an `attributes` array of `{ period, hotel, room }` triples. The documented response is a `rates` array; each entry is matched to the Combination it names, and the rate is the string on that entry. The Engine base URL and token are read from the environment when the client is built. The token is not a literal in source. The running stack supplies both. The caller passes the timeout: the sync path uses the sync timeout, and the cron uses the cron timeout. Each POST is a single attempt.

A pricing request for a known Combination still returns that Combination's rate from the Engine. Storage, freshness, and the error object arrive in the next pricing ticket. Suite examples intercept the client with WebMock and do not call the live Engine.

**Blocked by:** 01

**Status:** ready-for-agent

- [ ] A call for one Combination and a call for several Combinations both POST the Engine's pricing endpoint with an `attributes` array, and the rate string is taken from the `rates` entry that names that Combination.
- [ ] The client reads the base URL and the token from the environment at construction. Source contains no token literal, and the running stack supplies both.
- [ ] The caller passes the timeout. Each POST is a single attempt.
- [ ] A successful pricing request still returns the Engine's rate for that Combination.
- [ ] Suite examples intercept the client with WebMock and perform no live Engine call.
