#!/usr/bin/env bash
# Twenty concurrent GETs for one Combination. Watch for one Engine send.
# The stack is already up with local-fast and the observability profile.
set -euo pipefail
cd "$(dirname "$0")/../.."

url="http://localhost:3000/api/v1/pricing?period=Summer&hotel=FloatingPointResort&room=SingletonRoom"

# Clear the stamp too. The sweep does not take this lock, and a relevant
# Combination is sent on the next tick. That second POST is not a lock miss.
docker compose exec -T -e RAILS_LOG_LEVEL=error interview-dev ./bin/rails runner '
  combination = Combination.find_by!(period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom")
  combination.calculations.delete_all
  combination.update!(last_queried_at: nil)
  puts "combination_id=#{combination.id} Summer FloatingPointResort SingletonRoom"
'

echo "Firing 20 concurrent GETs"
seq 1 20 | xargs -P 20 -I{} curl -sS --connect-timeout 2 --max-time 15 -o /dev/null -w '%{http_code}\n' "$url" || true

cat <<'EOF'

Watch that combination_id in the web logs, and pricing:miss-lock: in Redis Commander.
One "acquired pricing miss lock", then one EngineClient.request_rates for this
Combination. Waiters log "waiting on pricing miss lock" and do not send.
The lock key is removed when the winner finishes. A crashed winner's key
expires after the sync timeout.
  docker compose logs -f interview-dev
  http://localhost:8082
  http://localhost:8081

A 24h miss Pause block (i:miss:|global| and b:|miss|) hides this. Wipe the stack, then bring it back:
  ./script/local_integration/nuke_containers_and_volumes.sh
EOF
