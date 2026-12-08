#!/usr/bin/env bash
# Scenario E — Shared breaker (stop rate-api to force failures)
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
source "$SCRIPT_DIR/../lib.sh"

require_compose_up
ensure_workdir
trap 'compose start rate-api >/dev/null 2>&1 || true; cleanup_workdir' EXIT

scenario_banner "E" "Shared breaker (engine_unavailable)"
boot_settings_hint

threshold="$(rails_runner 'print Pricing::Settings.current.breaker_threshold')"
cool_off="$(rails_runner 'print Pricing::Settings.current.breaker_cool_off_minutes')"
observe "breaker_threshold=$threshold  cool_off_minutes=$cool_off"

TRIPLES=(
  "$PERIOD|$HOTEL|$ROOM"
  "$PERIOD_B|$HOTEL_B|$ROOM_B"
  "$PERIOD_C|$HOTEL_C|$ROOM_C"
  "$PERIOD_D|$HOTEL_D|$ROOM_D"
  "$PERIOD_E|$HOTEL_E|$ROOM_E"
)

header "Setup — clear Pause + Stoplight, seed one fresh hit for short-circuit check"
redis_cli DEL 'i:miss:|global|' 'b:|miss|' >/dev/null || true
while IFS= read -r key; do
  [[ -z "$key" ]] && continue
  redis_cli DEL "$key" >/dev/null
done < <(redis_cli --scan --pattern 'stoplight:v5:*' || true)

# Seed a fresh Calculation on triple[0] while rate-api is healthy.
if ! rate_api_running; then
  compose start rate-api
  sleep 2
fi
clear_calcs_for "$PERIOD" "$HOTEL" "$ROOM" >/dev/null
seed="$WORKDIR/e_seed.json"
code_seed="$(pricing_get "$seed")"
expect_eq "seed status" "200" "$code_seed"
pause_seed="$(pause_miss_count)"
observe "seeded fresh rate; Pause miss=$pause_seed"

header "Stop rate-api and burn $threshold failing cold misses"
compose stop rate-api
ok "rate-api stopped"
sleep 1

# Clear calcs on triples we'll use to open the breaker (skip the seeded fresh one for burn).
for i in $(seq 1 "$threshold"); do
  IFS='|' read -r p h r <<<"${TRIPLES[$i]}"
  clear_calcs_for "$p" "$h" "$r" >/dev/null
done

pause_before_burn="$(pause_miss_count)"
for i in $(seq 1 "$threshold"); do
  IFS='|' read -r p h r <<<"${TRIPLES[$i]}"
  body="$WORKDIR/e_burn_${i}.json"
  retry="$WORKDIR/e_burn_${i}.retry"
  PRICING_RETRY_FILE="$retry" code="$(pricing_get "$body" "$p" "$h" "$r")"
  err="$(json_field "$body" '.error.code')"
  log "burn $i/$threshold  $p/$h/$r → HTTP $code  code=${err:-ok}  Retry-After=$(cat "$retry" 2>/dev/null || true)"
  hint "These should be engine_timeout / engine_error (send attempted) until the light opens"
done
pause_after_burn="$(pause_miss_count)"
observe "Pause miss after burn: $pause_after_burn (expect ~+$threshold vs $pause_before_burn; failures that POST still count)"
observe "Stoplight keys:"
stoplight_keys | head -20 || true

header "Next cold miss — expect engine_unavailable short-circuit (no Pause increment)"
IFS='|' read -r p h r <<<"${TRIPLES[0]}"
# Force miss on a different room of same period/hotel if needed — use triple that has no fresh calc.
# Use PERIOD_F which we cleared indirectly... clear one more.
clear_calcs_for "$PERIOD_F" "$HOTEL_F" "$ROOM_F" >/dev/null
body="$WORKDIR/e_open.json"
retry="$WORKDIR/e_open.retry"
PRICING_RETRY_FILE="$retry" code="$(pricing_get "$body" "$PERIOD_F" "$HOTEL_F" "$ROOM_F")"
err="$(json_field "$body" '.error.code')"
log "HTTP $code  error.code=$err  body=$(cat "$body")"
observe "Retry-After=$(cat "$retry" 2>/dev/null || true) (remaining cool-off)"
hint "Expect 503 engine_unavailable; short-circuit does NOT increment Pause"
expect_eq "open-breaker status" "503" "$code"
expect_eq "open-breaker code" "engine_unavailable" "$err"
pause_open="$(pause_miss_count)"
expect_eq "pause unchanged on short-circuit" "$pause_after_burn" "$pause_open"

header "Fresh Calculation still served while breaker is open"
bodyh="$WORKDIR/e_hit.json"
codeh="$(pricing_get "$bodyh" "$PERIOD" "$HOTEL" "$ROOM")"
pause_hit="$(pause_miss_count)"
log "HTTP $codeh  rate=$(json_field "$bodyh" '.rate')"
hint "Fresh hit path runs before the lock/breaker send — expect 200"
expect_eq "fresh hit while open" "200" "$codeh"
expect_eq "pause unchanged on hit" "$pause_open" "$pause_hit"

header "Cool-off watch (manual)"
hint "Wait ~${cool_off} minute(s), start rate-api, then one cold miss may probe through; success clears the light."
log "  docker compose start rate-api"
log "  # clear calcs for a triple, then:"
log "  curl -i '$(pricing_url "$PERIOD_B" "$HOTEL_B" "$ROOM_B")'"
hint "Or sleep locally: this script will optionally wait if WAIT_COOL_OFF=1"

if [[ "${WAIT_COOL_OFF:-0}" == "1" ]]; then
  wait_s=$((cool_off * 60 + 5))
  observe "Waiting ${wait_s}s for cool-off…"
  sleep "$wait_s"
  compose start rate-api
  sleep 2
  clear_calcs_for "$PERIOD_B" "$HOTEL_B" "$ROOM_B" >/dev/null
  bodyp="$WORKDIR/e_probe.json"
  codep="$(pricing_get "$bodyp" "$PERIOD_B" "$HOTEL_B" "$ROOM_B")"
  log "probe HTTP $codep  body=$(cat "$bodyp")"
  hint "Expect 200 after successful probe clears the light (or one more failure if rate-api still unhappy)"
fi

# Always restore rate-api for the next scenario
compose start rate-api >/dev/null 2>&1 || true
ok "Scenario E finished — rate-api restart attempted; compare EXPECTED vs OBSERVE above"
