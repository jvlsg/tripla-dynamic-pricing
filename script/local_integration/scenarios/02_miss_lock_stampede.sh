#!/usr/bin/env bash
# Scenario B — Miss lock stampede (scripted only)
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
source "$SCRIPT_DIR/../lib.sh"

require_compose_up
ensure_workdir
trap cleanup_workdir EXIT

scenario_banner "B" "Miss lock stampede (N=$STAMPEDE_N concurrent GETs)"
boot_settings_hint

if ! rate_api_running; then
  die "rate-api must be running for a happy stampede (docker compose start rate-api)"
fi

header "Setup"
clear_calcs_for "$PERIOD" "$HOTEL" "$ROOM" >/dev/null
before_pause="$(pause_miss_count)"
before_rows="$(calc_count_for "$PERIOD" "$HOTEL" "$ROOM")"
observe "Pause miss before=$before_pause  rows before=$before_rows"
hint "Expect exactly one Engine send for this Combination; waiters share the winner"

header "Action — ${STAMPEDE_N} parallel GETs"
stampede_get "$STAMPEDE_N" "$PERIOD" "$HOTEL" "$ROOM"
summarize_stampede

after_pause="$(pause_miss_count)"
after_rows="$(calc_count_for "$PERIOD" "$HOTEL" "$ROOM")"
observe "Pause miss after=$after_pause (expect $((before_pause + 1)))"
observe "rows after=$after_rows (expect $((before_rows + 1)))"
expect_eq "pause +1" "$((before_pause + 1))" "$after_pause"
expect_eq "rows +1" "$((before_rows + 1))" "$after_rows"

unique_rates="$(jq -r '.rate // empty' "$WORKDIR"/stampede/*.json 2>/dev/null | sort -u | wc -l | tr -d ' ')"
observe "distinct rates among bodies: $unique_rates (happy path expect 1)"
hint "Most responses should be 200 with the same rate/calculated_at."
hint "Acceptable under a tight SYNC_TIMEOUT: mix of 200 and lock_timeout/engine_timeout — still ≤1 Pause increment."

header "Lock gone after wave"
sleep 1
locks="$(miss_lock_keys | tr '\n' ' ')"
observe "miss-lock keys now: '${locks:-none}'"
hint "Expect no pricing:miss-lock:<id> after ~SYNC_TIMEOUT_SECONDS (default 2s)"

header "Serial follow-up must be a hit"
body="$WORKDIR/b_follow.json"
code="$(pricing_get "$body")"
pause3="$(pause_miss_count)"
log "HTTP $code  rate=$(json_field "$body" '.rate')"
expect_eq "follow-up status" "200" "$code"
expect_eq "pause unchanged on hit" "$after_pause" "$pause3"

header "Optional mid-flight TTL watch"
hint "Re-run with a second terminal: while true; do docker compose exec redis redis-cli KEYS 'pricing:miss-lock:*'; sleep 0.1; done"
ok "Scenario B finished — compare EXPECTED vs OBSERVE above"
