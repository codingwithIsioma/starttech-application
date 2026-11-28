#!/usr/bin/env bash
# Build the frontend and deploy it to S3 + CloudFront.
# Usage: FRONTEND_S3_BUCKET=<bucket> CLOUDFRONT_DISTRIBUTION_ID=<id> ./scripts/deploy-frontend.sh
set -euo pipefail

cd "$(dirname "$0")/../frontend"

npm ci
npm audit --audit-level=critical
VITE_API_BASE_URL=/api/v1 npm run build

aws s3 sync dist/ "s3://$FRONTEND_S3_BUCKET" --delete
aws cloudfront create-invalidation --distribution-id "$CLOUDFRONT_DISTRIBUTION_ID" --paths "/*"
