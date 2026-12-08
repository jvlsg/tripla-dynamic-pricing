#!/usr/bin/env bash
# Shared helpers for local integration scenarios A–F.
# Source from scenario scripts:  source "$(dirname "$0")/../lib.sh"
#
# Redis key shapes discovered from Pause 0.5.1 / Stoplight 5.8.3 / this app:
#   pricing:miss-lock:<combination_id>          miss lock (EX = SYNC_TIMEOUT_SECONDS)
#   pricing:miss-lock:<id>:<token>              waiter outcome
#   i:miss:|global|   /  b:|miss|               Pause miss history / block list
#   i:cron:|global|   /  b:|cron|               Pause cron history / block list
#   stoplight:v5:*                              Stoplight light "engine"

set -euo pipefail

LI_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$LI_ROOT/../.." && pwd)"

# --- defaults (override via env or env.local) ---------------------------------

BASE_URL="${BASE_URL:-http://localhost:3000}"
COMPOSE_FILE="${COMPOSE_FILE:-$REPO_ROOT/docker-compose.yml}"
COMPOSE_FAST_FILE="${COMPOSE_FAST_FILE:-$REPO_ROOT/docker-compose.local-fast.yml}"
COMPOSE_PROJECT_DIR="${COMPOSE_PROJECT_DIR:-$REPO_ROOT}"

PERIOD="${PERIOD:-Summer}"
HOTEL="${HOTEL:-FloatingPointResort}"
ROOM="${ROOM:-SingletonRoom}"

# Extra triples for multi-combination scenarios (Pause cap / cron relevancy).
PERIOD_B="${PERIOD_B:-Autumn}"
HOTEL_B="${HOTEL_B:-FloatingPointResort}"
ROOM_B="${ROOM_B:-SingletonRoom}"
PERIOD_C="${PERIOD_C:-Winter}"
HOTEL_C="${HOTEL_C:-GitawayHotel}"
ROOM_C="${ROOM_C:-BooleanTwin}"
PERIOD_D="${PERIOD_D:-Spring}"
HOTEL_D="${HOTEL_D:-RecursionRetreat}"
ROOM_D="${ROOM_D:-RestfulKing}"
PERIOD_E="${PERIOD_E:-Summer}"
HOTEL_E="${HOTEL_E:-GitawayHotel}"
ROOM_E="${ROOM_E:-RestfulKing}"
PERIOD_F="${PERIOD_F:-Autumn}"
HOTEL_F="${HOTEL_F:-RecursionRetreat}"
ROOM_F="${ROOM_F:-BooleanTwin}"

STAMPEDE_N="${STAMPEDE_N:-20}"
CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-2}"
CURL_MAX_TIME="${CURL_MAX_TIME:-15}"
WORKDIR="${WORKDIR:-/tmp/local_integration_$$}"

# --- colors / output ----------------------------------------------------------

if [[ -t 1 ]]; then
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_RED=$'\033[31m'
  C_CYAN=$'\033[36m'
  C_RESET=$'\033[0m'
else
  C_BOLD="" C_DIM="" C_GREEN="" C_YELLOW="" C_RED="" C_CYAN="" C_RESET=""
fi

log()   { printf '%s\n' "$*"; }
header(){ printf '\n%s== %s ==%s\n' "$C_BOLD" "$*" "$C_RESET"; }
hint()  { printf '%sEXPECTED:%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
observe(){ printf '%sOBSERVE:%s  %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
ok()    { printf '%sOK:%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn()  { printf '%sWARN:%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
fail()  { printf '%sFAIL:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }

die() {
  fail "$*"
  exit 1
}

# Soft compare: print match/mismatch, never exit (João validates manually).
expect_eq() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    ok "$label: got '$actual' (matches expected)"
  else
    warn "$label: expected '$expected', observed '$actual'"
  fi
}

expect_match() {
  local label="$1" pattern="$2" actual="$3"
  if [[ "$actual" =~ $pattern ]]; then
    ok "$label: '$actual' matches /$pattern/"
  else
    warn "$label: expected match /$pattern/, observed '$actual'"
  fi
}

# --- compose / tooling --------------------------------------------------------

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

compose() {
  # Prefer local-fast override when the file exists so env knobs match scenarios.
  if [[ -f "$COMPOSE_FAST_FILE" ]]; then
    docker compose -f "$COMPOSE_FILE" -f "$COMPOSE_FAST_FILE" --project-directory "$COMPOSE_PROJECT_DIR" "$@"
  else
    docker compose -f "$COMPOSE_FILE" --project-directory "$COMPOSE_PROJECT_DIR" "$@"
  fi
}

require_compose_up() {
  need_cmd docker
  need_cmd curl
  need_cmd jq
  compose ps --status running --services 2>/dev/null | grep -qx 'interview-dev' \
    || die "interview-dev is not running. Supported A–F bring-up: docker compose -f docker-compose.yml -f docker-compose.local-fast.yml up -d --build"
}

pricing_url() {
  local period="${1:-$PERIOD}" hotel="${2:-$HOTEL}" room="${3:-$ROOM}"
  printf '%s/api/v1/pricing?period=%s&hotel=%s&room=%s' \
    "$BASE_URL" "$period" "$hotel" "$room"
}

# GET pricing; writes body to $1, prints http_code on stdout, Retry-After on fd3 if set.
# Usage: code=$(pricing_get /tmp/body.json Summer FloatingPointResort SingletonRoom)
#        retry=$(cat /tmp/retry)  # optional via PRICING_RETRY_FILE
pricing_get() {
  local out_file="$1"
  local period="${2:-$PERIOD}" hotel="${3:-$HOTEL}" room="${4:-$ROOM}"
  local url retry_file hdr
  url="$(pricing_url "$period" "$hotel" "$room")"
  hdr="$(mktemp)"
  retry_file="${PRICING_RETRY_FILE:-}"

  local code
  code="$(curl -sS \
    --connect-timeout "$CURL_CONNECT_TIMEOUT" \
    --max-time "$CURL_MAX_TIME" \
    -D "$hdr" \
    -o "$out_file" \
    -w '%{http_code}' \
    "$url" || true)"

  if [[ -n "$retry_file" ]]; then
    awk 'BEGIN{IGNORECASE=1} /^Retry-After:/{gsub(/\r/,""); print $2; exit}' "$hdr" >"$retry_file" || true
  fi
  rm -f "$hdr"
  printf '%s' "$code"
}

json_field() {
  local file="$1" path="$2"
  jq -r "$path // empty" "$file" 2>/dev/null || true
}

# --- redis / postgres / rails via compose -------------------------------------

redis_cli() {
  compose exec -T redis redis-cli "$@"
}

psql_dev() {
  compose exec -T postgres psql -U postgres -d dynamic_pricing_development -v ON_ERROR_STOP=1 "$@"
}

rails_runner() {
  compose exec -T interview-dev ./bin/rails runner "$@"
}

combination_id() {
  local period="${1:-$PERIOD}" hotel="${2:-$HOTEL}" room="${3:-$ROOM}"
  rails_runner "c=Combination.find_by!(period: '$period', hotel: '$hotel', room: '$room'); print c.id"
}

calc_count_for() {
  local period="${1:-$PERIOD}" hotel="${2:-$HOTEL}" room="${3:-$ROOM}"
  rails_runner "c=Combination.find_by!(period: '$period', hotel: '$hotel', room: '$room'); print c.calculations.count"
}

fresh_calc_count_for() {
  local period="${1:-$PERIOD}" hotel="${2:-$HOTEL}" room="${3:-$ROOM}"
  rails_runner "c=Combination.find_by!(period: '$period', hotel: '$hotel', room: '$room'); print c.calculations.where('expires_at > ?', Time.current).count"
}

# Delete calculations for a triple so the next GET is a cold miss.
clear_calcs_for() {
  local period="${1:-$PERIOD}" hotel="${2:-$HOTEL}" room="${3:-$ROOM}"
  rails_runner "c=Combination.find_by!(period: '$period', hotel: '$hotel', room: '$room'); n=c.calculations.delete_all; print n"
}

# Prefer SQL backdate over sleeping FRESH_FOR (5 minutes).
expire_calcs_for() {
  local period="${1:-$PERIOD}" hotel="${2:-$HOTEL}" room="${3:-$ROOM}"
  rails_runner "c=Combination.find_by!(period: '$period', hotel: '$hotel', room: '$room'); n=c.calculations.update_all(expires_at: Time.current - 1); print n"
}

clear_last_queried_for() {
  local period="${1:-$PERIOD}" hotel="${2:-$HOTEL}" room="${3:-$ROOM}"
  rails_runner "c=Combination.find_by!(period: '$period', hotel: '$hotel', room: '$room'); c.update!(last_queried_at: nil); print 'ok'"
}

stamp_last_queried_for() {
  local period="${1:-$PERIOD}" hotel="${2:-$HOTEL}" room="${3:-$ROOM}"
  rails_runner "c=Combination.find_by!(period: '$period', hotel: '$hotel', room: '$room'); c.update!(last_queried_at: Time.current); print c.last_queried_at.utc.iso8601"
}

miss_lock_keys() {
  redis_cli --scan --pattern 'pricing:miss-lock:*' || true
}

pause_miss_keys() {
  redis_cli --scan --pattern 'i:miss:*'
  redis_cli --scan --pattern 'b:|miss|'
}

pause_cron_keys() {
  redis_cli --scan --pattern 'i:cron:*'
  redis_cli --scan --pattern 'b:|cron|'
}

stoplight_keys() {
  redis_cli --scan --pattern 'stoplight:v5:*' || true
}

print_redis_snapshot() {
  observe "Redis miss-lock keys: $(miss_lock_keys | tr '\n' ' ')"
  observe "Redis Pause miss keys: $(pause_miss_keys | tr '\n' ' ')"
  observe "Redis Pause cron keys: $(pause_cron_keys | tr '\n' ' ')"
  observe "Redis Stoplight keys (sample): $(stoplight_keys | head -5 | tr '\n' ' ')"
}

# Approximate Pause miss send count: sum of scores in the history zset.
pause_miss_count() {
  local key="i:miss:|global|"
  # ZRANGE with scores; sum second column. Empty key → 0.
  redis_cli ZRANGE "$key" 0 -1 WITHSCORES 2>/dev/null \
    | awk 'NR%2==0 {s+=$1} END {print s+0}'
}

pause_cron_count() {
  local key="i:cron:|global|"
  redis_cli ZRANGE "$key" 0 -1 WITHSCORES 2>/dev/null \
    | awk 'NR%2==0 {s+=$1} END {print s+0}'
}

jobs_running() {
  compose ps --status running --services 2>/dev/null | grep -qx 'interview-cron'
}

require_jobs_or_explain() {
  if jobs_running; then
    ok "interview-cron (bin/jobs) is running"
    return 0
  fi
  warn "interview-cron is not running — scenario F needs the jobs process."
  log "  Start it with the same compose files as web, e.g.:"
  log "    docker compose -f docker-compose.yml -f docker-compose.local-fast.yml up -d interview-cron"
  log "  Or: docker compose exec interview-dev ./bin/jobs   (foreground, separate terminal)"
  return 1
}

rate_api_running() {
  compose ps --status running --services 2>/dev/null | grep -qx 'rate-api'
}

ensure_workdir() {
  mkdir -p "$WORKDIR"
}

cleanup_workdir() {
  rm -rf "$WORKDIR"
}

# Parallel GETs. Writes /tmp style files under WORKDIR/stampede-{i}.{json,code}
# Uses xargs -P (portable) or GNU parallel when available.
stampede_get() {
  local n="${1:-$STAMPEDE_N}"
  local period="${2:-$PERIOD}" hotel="${3:-$HOTEL}" room="${4:-$ROOM}"
  local url
  url="$(pricing_url "$period" "$hotel" "$room")"
  ensure_workdir
  mkdir -p "$WORKDIR/stampede"

  if command -v parallel >/dev/null 2>&1; then
    seq 1 "$n" | parallel -j "$n" \
      "curl -sS --connect-timeout $CURL_CONNECT_TIMEOUT --max-time $CURL_MAX_TIME \
        -o '$WORKDIR/stampede/{}.json' -w '%{http_code}' '$url' > '$WORKDIR/stampede/{}.code'"
  else
    seq 1 "$n" | xargs -P "$n" -I{} bash -c \
      "curl -sS --connect-timeout $CURL_CONNECT_TIMEOUT --max-time $CURL_MAX_TIME \
        -o '$WORKDIR/stampede/{}.json' -w '%{http_code}' '$url' > '$WORKDIR/stampede/{}.code'"
  fi
}

summarize_stampede() {
  local dir="$WORKDIR/stampede"
  local codes rates
  codes="$(cat "$dir"/*.code 2>/dev/null | sort | uniq -c | sort -rn || true)"
  rates="$(jq -r '.rate // empty' "$dir"/*.json 2>/dev/null | sort | uniq -c | sort -rn || true)"
  observe "HTTP status histogram:"
  log "$codes"
  observe "rate histogram (200 bodies):"
  log "${rates:-"(none)"}"
}

boot_settings_hint() {
  observe "Boot knobs (from running interview-dev):"
  rails_runner "s=Pricing::Settings.current; puts({
    rails_env: Rails.env,
    force_ssl: Rails.application.config.force_ssl,
    miss_pause_cap: s.miss_pause_cap,
    cron_pause_cap: s.cron_pause_cap,
    refresh_interval_minutes: s.refresh_interval_minutes,
    relevancy_minutes: s.relevancy_minutes,
    breaker_threshold: s.breaker_threshold,
    breaker_cool_off_minutes: s.breaker_cool_off_minutes,
    sync_timeout_seconds: s.sync_timeout_seconds
  }.inspect)" || warn "could not read settings via rails runner"
  observe "A–F expect docker-compose.local-fast.yml (RAILS_ENV=production, tiny caps)."
}

scenario_banner() {
  local id="$1" title="$2"
  header "Scenario $id — $title"
  log "BASE_URL=$BASE_URL  triple=${PERIOD}/${HOTEL}/${ROOM}"
  log "WORKDIR=$WORKDIR"
}
