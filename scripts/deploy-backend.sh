#!/usr/bin/env bash
# Test, build, scan, push and deploy the backend to EKS.
# Usage: ./scripts/deploy-backend.sh
set -euo pipefail

cd "$(dirname "$0")/.."

AWS_REGION=us-east-1
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
REGISTRY=$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com
IMAGE=$REGISTRY/starttech-backend-api:$(git rev-parse HEAD)

(cd backend && go test ./...)

docker build --platform linux/amd64 -t "$IMAGE" backend

docker run --rm -v /var/run/docker.sock:/var/run/docker.sock aquasec/trivy:0.76.2 image \
  --exit-code 1 --ignore-unfixed --severity CRITICAL,HIGH "$IMAGE"

aws ecr get-login-password --region $AWS_REGION | docker login --username AWS --password-stdin "$REGISTRY"
docker push "$IMAGE"

sed -i.bak "s|image: .*starttech-backend-api:.*|image: $IMAGE|" k8s/deployment.yaml && rm k8s/deployment.yaml.bak

aws eks update-kubeconfig --name starttech-cluster --region $AWS_REGION
kubectl apply -f k8s/
kubectl rollout status deployment/backend-api --timeout=180s
