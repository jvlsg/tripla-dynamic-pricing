#!/usr/bin/env bash
# Scenario F — Cron sweep of relevant Combinations (needs interview-cron / bin/jobs)
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
source "$SCRIPT_DIR/../lib.sh"

WAIT_TICKS="${WAIT_TICKS:-2}"
# local-fast refresh is 1 minute; give a little slack.
TICK_SECONDS="${TICK_SECONDS:-70}"

require_compose_up
ensure_workdir
trap cleanup_workdir EXIT

scenario_banner "F" "Cron sweep of relevant Combinations"
boot_settings_hint

header "Prerequisite — jobs process"
if ! require_jobs_or_explain; then
  fail "Cannot exercise F without interview-cron (or a foreground ./bin/jobs)."
  log ""
  log "Jobs command (compose service already defined in docker-compose.yml):"
  log "  docker compose -f docker-compose.yml -f docker-compose.local-fast.yml up -d interview-cron"
  log "  docker compose logs -f interview-cron"
  log ""
  log "Foreground alternative inside the web container:"
  log "  docker compose exec interview-dev ./bin/jobs"
  exit 1
fi

relevancy="$(rails_runner 'print Pricing::Settings.current.relevancy_minutes')"
refresh="$(rails_runner 'print Pricing::Settings.current.refresh_interval_minutes')"
observe "relevancy_minutes=$relevancy  refresh_interval_minutes=$refresh"
hint "Use local-fast (REFRESH_INTERVAL_MINUTES=1, RELEVANCY_MINUTES=2) or this wait is long."

header "Setup — clear queried stamps + calcs; make 2–3 Combinations relevant via GET"
rails_runner 'Combination.update_all(last_queried_at: nil); print "cleared"'
# Leave most of the catalog untouched (last_queried_at null → not in sweep set).
HOT=(
  "$PERIOD|$HOTEL|$ROOM"
  "$PERIOD_B|$HOTEL_B|$ROOM_B"
  "$PERIOD_C|$HOTEL_C|$ROOM_C"
)
COLD_PERIOD="${PERIOD_D}" COLD_HOTEL="${HOTEL_D}" COLD_ROOM="${ROOM_D}"

for entry in "${HOT[@]}"; do
  IFS='|' read -r p h r <<<"$entry"
  clear_calcs_for "$p" "$h" "$r" >/dev/null
done
clear_calcs_for "$COLD_PERIOD" "$COLD_HOTEL" "$COLD_ROOM" >/dev/null

for entry in "${HOT[@]}"; do
  IFS='|' read -r p h r <<<"$entry"
  body="$WORKDIR/f_seed_${p}.json"
  code="$(pricing_get "$body" "$p" "$h" "$r")"
  log "queried $p/$h/$r → HTTP $code  rate=$(json_field "$body" '.rate')"
done

relevant_count="$(rails_runner "w=Time.current - Pricing::Settings.current.relevancy_minutes.minutes; print Combination.where(last_queried_at: w..).count")"
observe "relevant combinations now: $relevant_count (expect ${#HOT[@]})"
cold_lqa="$(rails_runner "c=Combination.find_by!(period: '$COLD_PERIOD', hotel: '$COLD_HOTEL', room: '$COLD_ROOM'); print c.last_queried_at.inspect")"
observe "cold triple last_queried_at: $cold_lqa (expect nil)"

rows_hot_before=0
for entry in "${HOT[@]}"; do
  IFS='|' read -r p h r <<<"$entry"
  n="$(calc_count_for "$p" "$h" "$r")"
  rows_hot_before=$((rows_hot_before + n))
done
rows_cold_before="$(calc_count_for "$COLD_PERIOD" "$COLD_HOTEL" "$COLD_ROOM")"
cron_before="$(pause_cron_count)"
observe "hot calc rows before wait=$rows_hot_before  cold rows=$rows_cold_before  cron Pause=$cron_before"

header "Wait for ~${WAIT_TICKS} sweep tick(s) (~$((WAIT_TICKS * TICK_SECONDS))s)"
hint "Watch: docker compose logs -f interview-cron"
hint "Expect batch POST(s) only for the hot set; new Calculations only on those ids"
hint "Empty relevant set → no Engine send (try reset --queried and wait one tick first if you want that subcase)"

for t in $(seq 1 "$WAIT_TICKS"); do
  observe "sleeping ${TICK_SECONDS}s for tick $t/$WAIT_TICKS…"
  sleep "$TICK_SECONDS"
done

rows_hot_after=0
for entry in "${HOT[@]}"; do
  IFS='|' read -r p h r <<<"$entry"
  n="$(calc_count_for "$p" "$h" "$r")"
  rows_hot_after=$((rows_hot_after + n))
  newest="$(rails_runner "c=Combination.find_by!(period: '$p', hotel: '$h', room: '$r'); print c.calculations.order(calculated_at: :desc).limit(1).pluck(:calculated_at).first&.utc&.iso8601")"
  observe "hot $p/$h/$r rows=$n newest=$newest"
done
rows_cold_after="$(calc_count_for "$COLD_PERIOD" "$COLD_HOTEL" "$COLD_ROOM")"
cron_after="$(pause_cron_count)"
observe "hot rows after=$rows_hot_after (expect > $rows_hot_before if sweep stored)"
observe "cold rows after=$rows_cold_after (expect $rows_cold_before — untouched)"
observe "cron Pause after=$cron_after (expect ≥ $cron_before + 1 if a batch POST went out)"

if (( rows_hot_after > rows_hot_before )); then
  ok "hot set gained calculation rows"
else
  warn "hot set row count did not grow — check interview-cron logs / breaker / cron Pause"
fi
expect_eq "cold set unchanged" "$rows_cold_before" "$rows_cold_after"

header "Open-breaker subcase (optional manual)"
hint "With rate-api stopped and breaker open, a sweep tick should send nothing and not increment cron Pause."
hint "  docker compose stop rate-api"
hint "  # open breaker via scenario E burn, then: docker compose logs -f interview-cron"
hint "  # observe 'sweep stopped: breaker open' and flat cron Pause count"

print_redis_snapshot
ok "Scenario F finished — compare EXPECTED vs OBSERVE above"
