#!/usr/bin/env bash
# Reset Redis coordination state and optionally wipe Calculations between scenarios.
# Keeps Combinations (catalog). Local only — FLUSHDB on Redis db 0.
#
# Usage:
#   ./script/local_integration/reset_local_state.sh
#   ./script/local_integration/reset_local_state.sh --calcs          # also DELETE FROM calculations
#   ./script/local_integration/reset_local_state.sh --queried        # also NULL last_queried_at
#   ./script/local_integration/reset_local_state.sh --all            # calcs + queried + redis flush
#   ./script/local_integration/reset_local_state.sh --targeted       # DEL Pause/Stoplight/miss-lock only (no FLUSHDB)

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

DO_CALCS=0
DO_QUERIED=0
TARGETED=0

for arg in "$@"; do
  case "$arg" in
    --calcs) DO_CALCS=1 ;;
    --queried) DO_QUERIED=1 ;;
    --all) DO_CALCS=1; DO_QUERIED=1 ;;
    --targeted) TARGETED=1 ;;
    -h|--help)
      sed -n '2,12p' "$0"
      exit 0
      ;;
    *)
      die "unknown arg: $arg (try --help)"
      ;;
  esac
done

require_compose_up

header "Reset local coordination state"

if [[ "$TARGETED" -eq 1 ]]; then
  observe "Targeted DEL of miss-lock / Pause / Stoplight keys (no FLUSHDB)"
  # Miss locks + waiter outcomes
  while IFS= read -r key; do
    [[ -z "$key" ]] && continue
    redis_cli DEL "$key" >/dev/null
  done < <(redis_cli --scan --pattern 'pricing:miss-lock:*' || true)

  # Pause miss + cron (history zsets and block lists)
  for key in 'i:miss:|global|' 'b:|miss|' 'i:cron:|global|' 'b:|cron|'; do
    redis_cli DEL "$key" >/dev/null || true
  done

  while IFS= read -r key; do
    [[ -z "$key" ]] && continue
    redis_cli DEL "$key" >/dev/null
  done < <(redis_cli --scan --pattern 'stoplight:v5:*' || true)

  ok "targeted Redis keys cleared"
else
  observe "FLUSHDB on Redis db 0 (local AOF will re-empty on next writes)"
  redis_cli FLUSHDB
  ok "Redis db 0 flushed"
fi

if [[ "$DO_CALCS" -eq 1 ]]; then
  n="$(rails_runner 'print Calculation.delete_all')"
  ok "deleted $n calculations (combinations kept)"
fi

if [[ "$DO_QUERIED" -eq 1 ]]; then
  rails_runner 'Combination.update_all(last_queried_at: nil); print Combination.count'
  ok "cleared last_queried_at on all combinations"
fi

print_redis_snapshot
hint "Run a scenario next, or curl $(pricing_url) for a smoke check."
