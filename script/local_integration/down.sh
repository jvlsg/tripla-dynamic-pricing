#!/usr/bin/env bash
# Stop the compose project and delete its volumes (Postgres and Redis).
set -euo pipefail
cd "$(dirname "$0")/../.."

docker compose \
  -f docker-compose.yml \
  -f script/local_integration/docker-compose.local-fast.yml \
  --profile observability \
  down -v --remove-orphans

cat <<'EOF'

Stack is down. Postgres and Redis volumes are gone. Bring it back with:

  up.sh
EOF
