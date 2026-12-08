#!/usr/bin/env bash
# Scenario D — Miss Pause cap → rate_pending
# Assumes local-fast MISS_PAUSE_CAP (default 5). Override with MISS_PAUSE_CAP=N if different.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
source "$SCRIPT_DIR/../lib.sh"

require_compose_up
ensure_workdir
trap cleanup_workdir EXIT

scenario_banner "D" "Miss Pause cap → rate_pending"
boot_settings_hint

cap="$(rails_runner 'print Pricing::Settings.current.miss_pause_cap')"
observe "Running miss_pause_cap=$cap (local-fast default is 3)"
hint "If this is still 200, recreate with docker-compose.local-fast.yml so the cap is tiny."

# Distinct triples so each cold miss can send without sharing a fresh row.
# Catalog has 36 Combinations; we only need cap+1 ≤ ~36 for local-fast.
mapfile -t TRIPLES < <(rails_runner "
  rows = Combination.order(:id).limit(${cap} + 1).pluck(:period, :hotel, :room)
  abort('need at least miss_pause_cap+1 combinations') if rows.size < ${cap} + 1
  rows.each { |p, h, r| puts [p, h, r].join('|') }
")
observe "Using $((${#TRIPLES[@]})) catalog triples for burn-in + capped miss"
if (( cap > 20 )); then
  warn "miss_pause_cap=$cap is large for a manual burn — prefer local-fast MISS_PAUSE_CAP=5"
fi

header "Setup — flush Pause + clear calcs for the first $((cap + 1)) triples"
# Targeted clear of Pause so we start from zero without wiping Stoplight mid-debug.
redis_cli DEL 'i:miss:|global|' 'b:|miss|' >/dev/null || true
for i in $(seq 0 "$cap"); do
  IFS='|' read -r p h r <<<"${TRIPLES[$i]}"
  clear_calcs_for "$p" "$h" "$r" >/dev/null
done
before="$(pause_miss_count)"
observe "Pause miss count after reset: $before (expect 0)"
expect_eq "pause cleared" "0" "$before"

header "Action — $cap cold misses (should send / 200)"
for i in $(seq 0 $((cap - 1))); do
  IFS='|' read -r p h r <<<"${TRIPLES[$i]}"
  body="$WORKDIR/d_${i}.json"
  code="$(pricing_get "$body" "$p" "$h" "$r")"
  log "miss $((i + 1))/$cap  $p/$h/$r → HTTP $code  rate=$(json_field "$body" '.rate')"
  expect_eq "miss $((i + 1)) status" "200" "$code"
done
mid="$(pause_miss_count)"
observe "Pause miss after $cap sends: $mid (expect $cap)"
expect_eq "pause at cap" "$cap" "$mid"

header "Action — next cold miss should be rate_pending (no further Pause increment)"
IFS='|' read -r p h r <<<"${TRIPLES[$cap]}"
body="$WORKDIR/d_pending.json"
retry="$WORKDIR/d_pending.retry"
PRICING_RETRY_FILE="$retry" code="$(pricing_get "$body" "$p" "$h" "$r")"
log "HTTP $code  body=$(cat "$body")"
retry_after="$(cat "$retry" 2>/dev/null || true)"
observe "Retry-After=$retry_after"
hint "Expect 503, error.code=rate_pending, Retry-After ≤ refresh_interval_minutes*60"
hint "Optional last_expired_rate when an older Calculation exists for that triple"
expect_eq "capped status" "503" "$code"
err="$(json_field "$body" '.error.code')"
expect_eq "error code" "rate_pending" "$err"
after="$(pause_miss_count)"
expect_eq "pause NOT incremented on rate_pending" "$mid" "$after"

# last_queried_at should still be stamped
lqa="$(rails_runner "c=Combination.find_by!(period: '$p', hotel: '$h', room: '$r'); print c.last_queried_at.present?")"
observe "last_queried_at present on capped miss? $lqa (expect true)"
expect_eq "last_queried_at stamped" "true" "$lqa"

header "Fresh hit while capped still 200"
# Re-use a triple that already has a fresh Calculation from the burn-in loop.
IFS='|' read -r p h r <<<"${TRIPLES[0]}"
bodyh="$WORKDIR/d_hit.json"
codeh="$(pricing_get "$bodyh" "$p" "$h" "$r")"
pause_hit="$(pause_miss_count)"
log "HTTP $codeh  rate=$(json_field "$bodyh" '.rate')"
hint "Fresh Calculation is still served while the miss budget is blocked"
expect_eq "hit while capped" "200" "$codeh"
expect_eq "pause unchanged on hit" "$after" "$pause_hit"

print_redis_snapshot
ok "Scenario D finished — compare EXPECTED vs OBSERVE above"
