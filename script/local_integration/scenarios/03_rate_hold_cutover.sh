#!/usr/bin/env bash
# Scenario C — Rate hold + cutover via SQL expiry backdate
# Hold: flood reads while fresh. Cutover: backdate expires_at (prefer over 5m sleep).
# Cron cutover is covered lightly in scenario F once jobs are up.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
source "$SCRIPT_DIR/../lib.sh"

HOLD_SECONDS="${HOLD_SECONDS:-12}"
HOLD_PARALLEL="${HOLD_PARALLEL:-8}"

require_compose_up
ensure_workdir
trap cleanup_workdir EXIT

scenario_banner "C" "Rate hold / cutover (SQL backdate)"
boot_settings_hint

header "Setup — ensure one fresh Calculation"
clear_calcs_for "$PERIOD" "$HOTEL" "$ROOM" >/dev/null
body0="$WORKDIR/c0.json"
code0="$(pricing_get "$body0")"
expect_eq "seed miss status" "200" "$code0"
rate0="$(json_field "$body0" '.rate')"
calc0="$(json_field "$body0" '.calculated_at')"
pause0="$(pause_miss_count)"
rows0="$(calc_count_for "$PERIOD" "$HOTEL" "$ROOM")"
observe "seeded rate=$rate0 calculated_at=$calc0 pause=$pause0 rows=$rows0"

header "Hold — flood reads for ${HOLD_SECONDS}s"
hint "All 200; Pause miss count unchanged; same calculated_at"
end=$((SECONDS + HOLD_SECONDS))
hold_dir="$WORKDIR/hold"
mkdir -p "$hold_dir"
i=0
while (( SECONDS < end )); do
  i=$((i + 1))
  seq 1 "$HOLD_PARALLEL" | xargs -P "$HOLD_PARALLEL" -I{} bash -c \
    "curl -sS --max-time $CURL_MAX_TIME -o '$hold_dir/${i}-{}.json' -w '%{http_code}' \
      '$(pricing_url)' > '$hold_dir/${i}-{}.code'" || true
done
hold_codes="$(cat "$hold_dir"/*.code 2>/dev/null | sort | uniq -c | sort -rn || true)"
observe "hold HTTP histogram over ~${HOLD_SECONDS}s:"
log "$hold_codes"
pause1="$(pause_miss_count)"
expect_eq "pause unchanged during hold" "$pause0" "$pause1"
sample_calc="$(jq -r '.calculated_at // empty' "$hold_dir"/*.json 2>/dev/null | sort -u | head -1)"
observe "sample calculated_at under hold: $sample_calc (expect $calc0)"

header "Cutover via expiry — SQL backdate (no 5-minute wait)"
expired="$(expire_calcs_for "$PERIOD" "$HOTEL" "$ROOM")"
ok "backdated expires_at on $expired row(s)"
fresh_before="$(fresh_calc_count_for "$PERIOD" "$HOTEL" "$ROOM")"
observe "fresh calculations now: $fresh_before (expect 0)"

body1="$WORKDIR/c1.json"
code1="$(pricing_get "$body1")"
rate1="$(json_field "$body1" '.rate')"
calc1="$(json_field "$body1" '.calculated_at')"
pause2="$(pause_miss_count)"
rows1="$(calc_count_for "$PERIOD" "$HOTEL" "$ROOM")"
log "HTTP $code1  rate=$rate1 calculated_at=$calc1"
hint "Expect 200 miss path again: new calculated_at, Pause +1, rows +1"
expect_eq "cutover status" "200" "$code1"
if [[ -n "$calc1" && "$calc1" != "$calc0" ]]; then
  ok "calculated_at changed ($calc0 → $calc1)"
else
  warn "calculated_at did not change — check Engine / logs"
fi
expect_eq "pause +1 after cutover miss" "$((pause1 + 1))" "$pause2"
expect_eq "rows +1 after cutover" "$((rows0 + 1))" "$rows1"

header "Manual checklist"
hint "Hold: Pause flat. Cutover: new Calculation row; clients see newer calculated_at."
hint "Cron-driven cutover (without expiry): see scenario F with local-fast REFRESH_INTERVAL_MINUTES=1."
ok "Scenario C finished — compare EXPECTED vs OBSERVE above"
