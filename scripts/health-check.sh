#!/usr/bin/env bash
# Check that the backend and frontend are up.
# Usage: CF_DOMAIN=<dxxxx.cloudfront.net> ./scripts/health-check.sh
set -euo pipefail

echo "== Pods"
kubectl rollout status deployment/backend-api --timeout=60s
kubectl get pods -l app=backend-api

echo "== Backend health (in pod)"
kubectl exec deploy/backend-api -- wget -qO- localhost:8080/health
echo

echo "== Frontend via CloudFront"
curl -sf -o /dev/null "https://$CF_DOMAIN/" && echo "frontend OK"

echo "== API via CloudFront"
curl -sf "https://$CF_DOMAIN/api/v1/health"
echo
