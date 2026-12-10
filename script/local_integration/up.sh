#!/usr/bin/env bash
# Start the compose project.
set -euo pipefail
cd "$(dirname "$0")/../.."

docker compose \
  -f docker-compose.yml \
  -f script/local_integration/docker-compose.local-fast.yml \
  --profile observability \
  up -d --build

cat <<'EOF'

Stack is up. Watch the logs with:

  docker compose logs -f <service-name> 
  or access the web UIs:
  http://localhost:8081
  http://localhost:8082
EOF
