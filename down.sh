#!/usr/bin/env bash
# Stop the base compose project and delete its volumes (Postgres and Redis).
# The observability profile is included so those UIs stop if they were started.
set -euo pipefail
cd "$(dirname "$0")"

docker compose \
  -f docker-compose.yml \
  --profile observability \
  down -v --remove-orphans

cat <<'EOF'

Stack is down. Postgres and Redis volumes are gone. Bring it back with:

  ./up.sh
EOF
