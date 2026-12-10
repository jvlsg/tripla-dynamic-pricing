## Agent skills

### Issue tracker

Issues live as local markdown under `docs/issues/`. See `docs/agents/issue-tracker.md`.

### Domain docs

Single-context: one `GLOSSARY.md` and `docs/adr/` at the repo root. See `docs/agents/domain.md`.

### Pricing layers

`Api::V1::PricingController` is the HTTP layer. `PricingService` owns queries, the engine, the miss lock, and rate limiting. Tests stay on that cut. See `.cursor/rules/pricing-layers.mdc`.

### Test logging

Tests should never assert on logging. See `.cursor/rules/no-log-assertions.mdc`.

### Local setup and tests

`./up.sh` and `./down.sh` run the base compose stack. Observability is the `observability` compose profile. App tests and `bin/live-test` are in `docs/agents/local-setup.md`.
