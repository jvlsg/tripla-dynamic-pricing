#!/usr/bin/env bash
# Four cold misses. Local-fast sets MISS_PAUSE_CAP=3, so the fourth is rate_pending.
# The stack is already up with local-fast and the observability profile.
set -euo pipefail
cd "$(dirname "$0")/../.."

triples=(
  "Summer|FloatingPointResort|SingletonRoom"
  "Autumn|FloatingPointResort|SingletonRoom"
  "Winter|FloatingPointResort|SingletonRoom"
  "Spring|FloatingPointResort|SingletonRoom"
)

echo "Cleared calculations:"
docker compose exec -T -e RAILS_LOG_LEVEL=error interview-dev ./bin/rails runner '
  [
    %w[Summer FloatingPointResort SingletonRoom],
    %w[Autumn FloatingPointResort SingletonRoom],
    %w[Winter FloatingPointResort SingletonRoom],
    %w[Spring FloatingPointResort SingletonRoom]
  ].each do |period, hotel, room|
    combination = Combination.find_by!(period: period, hotel: hotel, room: room)
    combination.calculations.delete_all
    puts "#{combination.id} #{period} #{hotel} #{room}"
  end
'

echo
echo "Four cold misses. The fourth should be 503 rate_pending."
for triple in "${triples[@]}"; do
  IFS='|' read -r period hotel room <<<"$triple"
  echo
  echo "-- ${period} / ${hotel} / ${room}"
  curl -sS --connect-timeout 2 --max-time 15 -w '\nHTTP %{http_code}\n' \
    "http://localhost:3000/api/v1/pricing?period=${period}&hotel=${hotel}&room=${room}" || true
done

echo
echo "-- follow-up Summer / FloatingPointResort / SingletonRoom"
echo "When the first miss stored a rate, this is a fresh 200."
curl -sS --connect-timeout 2 --max-time 15 -w '\nHTTP %{http_code}\n' \
  "http://localhost:3000/api/v1/pricing?period=Summer&hotel=FloatingPointResort&room=SingletonRoom" || true

cat <<'EOF'

Watch the combination ids above:
  docker compose logs -f interview-dev
  http://localhost:8082
  http://localhost:8081

If the first miss is already rate_pending, the 24h miss Pause block is still set
(i:miss:|global| and b:|miss|). Wipe the stack, then bring it back:
  ./script/local_integration/nuke_containers_and_volumes.sh
EOF
