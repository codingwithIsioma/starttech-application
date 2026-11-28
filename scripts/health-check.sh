#!/usr/bin/env bash
# Check that the backend and frontend are up.
# Usage: ./scripts/health-check.sh
set -euo pipefail

CF_DOMAIN=$(aws cloudfront list-distributions --region us-east-1 \
  --query "DistributionList.Items[?Origins.Items[?Id=='S3-Frontend']].DomainName | [0]" --output text)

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
