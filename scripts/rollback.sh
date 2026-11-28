#!/usr/bin/env bash
# Roll the backend back to the previous revision (or a given one).
# Usage: ./scripts/rollback.sh [revision]
set -euo pipefail

kubectl rollout history deployment/backend-api

if [ -n "${1:-}" ]; then
  kubectl rollout undo deployment/backend-api --to-revision="$1"
else
  kubectl rollout undo deployment/backend-api
fi

kubectl rollout status deployment/backend-api --timeout=180s
