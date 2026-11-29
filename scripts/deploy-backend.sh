#!/usr/bin/env bash
# Test, build, scan, push and deploy the backend to EKS.
# Usage: ./scripts/deploy-backend.sh
set -euo pipefail

cd "$(dirname "$0")/.."

AWS_REGION=us-east-1
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
REGISTRY=$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com
IMAGE=$REGISTRY/starttech-backend-api:$(git rev-parse HEAD)
REDIS_HOST=$(aws elasticache describe-cache-clusters --region $AWS_REGION --cache-cluster-id starttech-redis \
  --show-cache-node-info --query 'CacheClusters[0].CacheNodes[0].Endpoint.Address' --output text)
CF_DOMAIN=$(aws cloudfront list-distributions \
  --query "DistributionList.Items[?Origins.Items[?Id=='S3-Frontend']].DomainName | [0]" --output text)

(cd backend && go test ./...)

docker build --platform linux/amd64 -t "$IMAGE" backend

docker run --rm -v /var/run/docker.sock:/var/run/docker.sock aquasec/trivy:0.76.2 image \
  --exit-code 1 --ignore-unfixed --severity CRITICAL,HIGH "$IMAGE"

aws ecr get-login-password --region $AWS_REGION | docker login --username AWS --password-stdin "$REGISTRY"
docker push "$IMAGE"

sed -i.bak "s|image: .*starttech-backend-api:.*|image: $IMAGE|" k8s/deployment.yaml && rm k8s/deployment.yaml.bak
sed -i.bak "s|__REDIS_HOST__|$REDIS_HOST|g; s|__CF_DOMAIN__|$CF_DOMAIN|g" k8s/deployment.yaml && rm k8s/deployment.yaml.bak

aws eks update-kubeconfig --name starttech-cluster --region $AWS_REGION
kubectl apply -f k8s/
kubectl rollout status deployment/backend-api --timeout=180s
