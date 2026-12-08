#!/usr/bin/env bash
# Scenario A — Cold miss → store → fresh hit (baseline)
# Manual ✓ / Scripted ✓
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
source "$SCRIPT_DIR/../lib.sh"

require_compose_up
ensure_workdir
trap cleanup_workdir EXIT

scenario_banner "A" "Cold miss → store → fresh hit"
boot_settings_hint

header "Setup"
observe "Clear calculations for ${PERIOD}/${HOTEL}/${ROOM} so the first GET is a cold miss"
deleted="$(clear_calcs_for "$PERIOD" "$HOTEL" "$ROOM")"
ok "deleted $deleted prior calculation row(s)"
before_pause="$(pause_miss_count)"
observe "Pause miss count before: $before_pause"

header "Action 1 — cold miss"
body1="$WORKDIR/a1.json"
retry1="$WORKDIR/a1.retry"
PRICING_RETRY_FILE="$retry1" code1="$(pricing_get "$body1")"
log "HTTP $code1  body=$(cat "$body1")"
hint "Expect HTTP 200 with rate, calculated_at, expires_at"
expect_eq "status" "200" "$code1"
rate1="$(json_field "$body1" '.rate')"
calc_at1="$(json_field "$body1" '.calculated_at')"
exp1="$(json_field "$body1" '.expires_at')"
observe "rate=$rate1 calculated_at=$calc_at1 expires_at=$exp1"

after_pause="$(pause_miss_count)"
rows="$(calc_count_for "$PERIOD" "$HOTEL" "$ROOM")"
observe "Pause miss count after miss: $after_pause (expect +1 vs $before_pause)"
observe "calculations rows for triple: $rows (expect 1)"
expect_eq "pause increment" "$((before_pause + 1))" "$after_pause"
expect_eq "row count" "1" "$rows"
hint "Logs: docker compose logs interview-dev | grep -i engine — expect one Engine POST"

header "Action 2 — fresh hit (same triple, no Engine send)"
body2="$WORKDIR/a2.json"
code2="$(pricing_get "$body2")"
log "HTTP $code2  body=$(cat "$body2")"
hint "Expect HTTP 200, same rate/calculated_at as Action 1; Pause unchanged"
expect_eq "status" "200" "$code2"
rate2="$(json_field "$body2" '.rate')"
calc_at2="$(json_field "$body2" '.calculated_at')"
expect_eq "rate unchanged" "$rate1" "$rate2"
expect_eq "calculated_at unchanged" "$calc_at1" "$calc_at2"
pause2="$(pause_miss_count)"
expect_eq "pause unchanged on hit" "$after_pause" "$pause2"
rows2="$(calc_count_for "$PERIOD" "$HOTEL" "$ROOM")"
expect_eq "still one row" "1" "$rows2"

header "Manual checklist"
hint "Confirm interview-dev logs show a single Engine request between Action 1 and 2."
hint "Redis: pricing:miss-lock:* should be absent after the miss completes."
print_redis_snapshot
ok "Scenario A finished — compare EXPECTED vs OBSERVE above"
