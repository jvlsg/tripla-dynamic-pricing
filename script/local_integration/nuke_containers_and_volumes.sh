#!/usr/bin/env bash
# Alias used by scenario hints. Same as down.sh: stop the stack and delete volumes.
set -euo pipefail
exec "$(cd "$(dirname "$0")" && pwd)/down.sh"
