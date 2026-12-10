#!/usr/bin/env bash
# Start the base compose project (docker-compose.yml only).
# Observability UIs stay off. Turn them on with the profile below.
set -euo pipefail
cd "$(dirname "$0")"

docker compose \
  -f docker-compose.yml \
  up -d --build

cat <<'EOF'

Stack is up. Pricing API: http://localhost:3000

Optional Postgres and Redis UIs:

  docker compose --profile observability up -d

  http://localhost:8081
  http://localhost:8082

Watch logs with:

  docker compose logs -f <service-name>
EOF
