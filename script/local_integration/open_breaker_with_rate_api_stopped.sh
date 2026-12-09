#!/usr/bin/env bash
# Stop rate-api, then four cold misses. Local-fast BREAKER_THRESHOLD is 3.
# The fourth response should be engine_unavailable. rate-api is started again on the way out.
# The stack is already up with local-fast and the observability profile.
set -euo pipefail
cd "$(dirname "$0")/../.."

triples=(
  "Summer|GitawayHotel|SingletonRoom"
  "Autumn|GitawayHotel|SingletonRoom"
  "Winter|GitawayHotel|SingletonRoom"
  "Spring|GitawayHotel|SingletonRoom"
)

start_rate_api() {
  docker compose start rate-api >/dev/null
  echo "Started rate-api."
}
trap start_rate_api EXIT

echo "Cleared calculations:"
docker compose exec -T -e RAILS_LOG_LEVEL=error interview-dev ./bin/rails runner '
  [
    %w[Summer GitawayHotel SingletonRoom],
    %w[Autumn GitawayHotel SingletonRoom],
    %w[Winter GitawayHotel SingletonRoom],
    %w[Spring GitawayHotel SingletonRoom]
  ].each do |period, hotel, room|
    combination = Combination.find_by!(period: period, hotel: hotel, room: room)
    combination.calculations.delete_all
    puts "#{combination.id} #{period} #{hotel} #{room}"
  end
'

docker compose stop rate-api
echo
echo "rate-api is stopped. Three failures open the breaker. The fourth should be 503 engine_unavailable."
for triple in "${triples[@]}"; do
  IFS='|' read -r period hotel room <<<"$triple"
  echo
  echo "-- ${period} / ${hotel} / ${room}"
  curl -sS --connect-timeout 2 --max-time 15 -w '\nHTTP %{http_code}\n' \
    "http://localhost:3000/api/v1/pricing?period=${period}&hotel=${hotel}&room=${room}" || true
done

cat <<'EOF'

Watch for engine_unavailable in the web logs, and the Stoplight keys in Redis Commander.
  docker compose logs -f interview-dev
  http://localhost:8082
  http://localhost:8081

If these responses are rate_pending, the 24h miss Pause block is still set
(i:miss:|global| and b:|miss|). Wipe the stack, then bring it back:
  ./script/local_integration/nuke_containers_and_volumes.sh
EOF
