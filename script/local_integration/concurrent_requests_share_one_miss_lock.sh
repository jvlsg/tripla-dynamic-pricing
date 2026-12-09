#!/usr/bin/env bash
# Twenty concurrent GETs for one Combination. Watch for one Engine send.
# The stack is already up with local-fast and the observability profile.
set -euo pipefail
cd "$(dirname "$0")/../.."

url="http://localhost:3000/api/v1/pricing?period=Summer&hotel=FloatingPointResort&room=SingletonRoom"

docker compose exec -T -e RAILS_LOG_LEVEL=error interview-dev ./bin/rails runner '
  combination = Combination.find_by!(period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom")
  combination.calculations.delete_all
  puts "combination_id=#{combination.id} Summer FloatingPointResort SingletonRoom"
'

echo "Firing 20 concurrent GETs"
seq 1 20 | xargs -P 20 -I{} curl -sS --connect-timeout 2 --max-time 15 -o /dev/null -w '%{http_code}\n' "$url" || true

cat <<'EOF'

Watch that combination_id in the web logs, and pricing:miss-lock: in Redis Commander.
One Engine send, then the lock key expires in a couple of seconds.
  docker compose logs -f interview-dev
  http://localhost:8082
  http://localhost:8081

A 24h miss Pause block (i:miss:|global| and b:|miss|) hides this. Wipe the stack, then bring it back:
  ./script/local_integration/nuke_containers_and_volumes.sh
EOF
