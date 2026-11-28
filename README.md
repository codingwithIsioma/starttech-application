# StartTech Application

Application source code, Kubernetes manifests and CI/CD pipelines for **MuchToDo**, a full-stack to-do app with a React frontend and a Go REST API backend. It's deployed to AWS on Amazon EKS behind a single CloudFront distribution.

The infrastructure (VPC, EKS, S3, CloudFront, ElastiCache, ECR) is provisioned separately by the **`starttech-infra`** repository (Terraform). Deploy the infra first, then this repo.

---

## Architecture

```
                         ┌──────────────────────────────────────────┐
                         │   CloudFront (single distribution, HTTPS) │
 Browser ── HTTPS ──────▶│                                          │
                         │  *        ──▶ S3-Frontend  (OAC)          │──▶ S3 bucket (React build)
                         │  /api/*   ──▶ ALB-Backend  (HTTP, no cache)│──┐
                         └──────────────────────────────────────────┘  │
                                                                       ▼
                                        ALB (AWS Load Balancer Controller, ingress group "starttech")
                                          rule: /api (Prefix)
                                          rewrite: ^/api/v1/(.*)$ → /$1
                                                                       │
                                                                       ▼
                                         Service backend-api (ClusterIP :8080)
                                                                       │
                                                                       ▼
                                   Deployment backend-api (2 pods, Go API :8080)
                                          │                         │
                                          ▼                         ▼
                              MongoDB Atlas (MONGO_URI)   ElastiCache Redis (REDIS_HOST)
```

| Component | Where it runs |
|---|---|
| Frontend (React + Vite) | Static build in S3, served by CloudFront (origin `S3-Frontend`) |
| Backend (Go / Gin) | EKS cluster `starttech-cluster`, image from ECR repo `starttech-backend-api` |
| Database | MongoDB Atlas |
| Cache | ElastiCache Redis `starttech-redis` |
| Logs | JSON on stdout, which Container Insights or FluentBit can collect |

### Why one CloudFront domain serves both frontend and API

CloudFront serves the frontend over HTTPS. The ALB only serves HTTP because it has no custom domain or certificate. Browsers block an HTTPS page from calling an HTTP API (mixed content), so CloudFront acts as a reverse proxy for both:

- Any path except `/api/*` goes to S3. A 403 or 404 from S3 is rewritten to `/index.html` with status 200, so client-side routes like `/todos` still load on refresh.
- `/api/*` goes to the ALB with caching disabled (TTL 0), forwarding all headers, cookies and query strings.

The frontend calls the API with relative paths (`/api/v1/...`), so the browser only ever talks to the CloudFront domain.

### How `/api/v1` reaches a backend without that prefix

The backend serves its routes at the root (`/health`, `/auth/*`, `/tasks/*`, `/users/*`). The application source code isn't modified, so the prefix is handled in configuration:

1. The frontend is built with `VITE_API_BASE_URL=/api/v1`, so `apiClient.get('/tasks')` requests `/api/v1/tasks`.
2. CloudFront matches `/api/*` and forwards the path unchanged to the ALB.
3. The ALB Ingress rule matches `/api` (Prefix), and the `transforms.backend-api` URL rewrite turns `/api/v1/tasks` into `/tasks`.
4. The pod receives `/tasks`.

---

## Repository structure

```
starttech-application/
├── .github/workflows/
│   ├── frontend-ci-cd.yml   # npm ci → audit → build → S3 sync → CloudFront invalidation
│   └── backend-ci-cd.yml    # go test → docker build → Trivy → ECR push → kubectl apply → rollout status
├── frontend/                # React (Vite) source
├── backend/                 # Go API source + Dockerfile (entrypoint: cmd/api/main.go)
├── k8s/
│   ├── deployment.yaml      # ConfigMap (.env keys) + Deployment
│   ├── service.yaml         # ClusterIP service on 8080
│   └── ingress.yaml         # ALB ingress with /api/v1 prefix rewrite
├── scripts/
│   ├── deploy-frontend.sh
│   ├── deploy-backend.sh
│   ├── health-check.sh
│   └── rollback.sh
└── README.md
```

---

## Prerequisites

- **Infrastructure deployed** from `starttech-infra`. That repo creates the EKS cluster, the AWS Load Balancer Controller, the base ALB ingress, S3, CloudFront, ECR and ElastiCache.
- **A MongoDB Atlas cluster.** Under **Network Access**, allow the VPC's NAT gateway public IP. All traffic from the EKS nodes leaves through it.
- **Local tools** (only needed for the scripts and manual steps): `aws` CLI v2, `kubectl`, `docker`, `go`, `node`/`npm`, `gh` (optional).
- **AWS CLI region set to `us-east-1`:**
  ```bash
  export AWS_DEFAULT_REGION=us-east-1
  aws eks update-kubeconfig --name starttech-cluster --region us-east-1
  ```

---

## Configuration

### GitHub Actions secrets and variables

Set these under **Settings → Secrets and variables → Actions**:

| Name | Type | Value |
|---|---|---|
| `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` | Secret | Deployer IAM user. It needs an EKS access entry on the cluster |
| `AWS_REGION` | Variable | `us-east-1` |
| `ECR_REPOSITORY` | Variable | `starttech-backend-api` |
| `EKS_CLUSTER_NAME` | Secret | `starttech-cluster` |
| `MONGO_URI` | Secret | Atlas connection string (`mongodb+srv://...`) |
| `JWT_SECRET_KEY` | Secret | Long random string, for example `openssl rand -base64 48` |
| `FRONTEND_S3_BUCKET` | Secret | `starttech-frontend-bucket-<account-id>` |
| `CLOUDFRONT_DISTRIBUTION_ID` | Secret | CloudFront distribution ID (`E...`) |

`CLOUDFRONT_DISTRIBUTION_ID` changes whenever the infrastructure is recreated. Get the new value with:
```bash
aws cloudfront list-distributions \
  --query "DistributionList.Items[?Origins.Items[?Id=='S3-Frontend']].Id | [0]" --output text
```

### Backend environment (`k8s/deployment.yaml`)

| Variable | Source | Notes |
|---|---|---|
| `MONGO_URI`, `JWT_SECRET_KEY` | Secret `backend-api-secrets` | Created by the pipeline from GitHub secrets. Never committed |
| `REDIS_HOST` | Plain value | ElastiCache primary endpoint |
| `REDIS_ADDR` | `$(REDIS_HOST):6379` | The address the app actually reads, built from `REDIS_HOST` |
| `ENABLE_CACHE` | `true` | |
| `COOKIE_DOMAINS` | CloudFront domain | Required for the login cookie to be accepted |
| `ALLOWED_ORIGINS` | `https://<cloudfront-domain>` | |
| `LOG_FORMAT` / `LOG_LEVEL` | `json` / `INFO` | Structured logs on stdout |
| `PORT`, `DB_NAME`, `SECURE_COOKIE` | Plain values | |

After the infrastructure is recreated, update `REDIS_HOST`, `COOKIE_DOMAINS` and `ALLOWED_ORIGINS` with the new endpoint and domain.

**Why there's a ConfigMap mounted at `/app/.env`:** the backend loads config with Viper, which only reads environment variables for keys it already knows from its `.env` file. The image's default `.env` doesn't list some keys, such as `REDIS_ADDR`, so those env vars would be ignored. The `backend-api-dotenv` ConfigMap replaces that file with one listing every key; the actual values still come from the `env:` section. **If you add a new env var to the Deployment, add its key to the ConfigMap too.**

### Frontend

The only build-time setting is `VITE_API_BASE_URL=/api/v1`. It's set in the workflow's build step and in `scripts/deploy-frontend.sh`. `frontend/.env.example` (`http://localhost:8080`) is only for local development.

---

## Deployment

### Automatic (GitHub Actions)

Both pipelines run on pushes to `main`. You can also start them manually from the **Actions** tab or with `gh workflow run`.

**Frontend: `frontend-ci-cd.yml`** (runs on changes to `frontend/**`)
1. `npm ci`
2. `npm audit` security scan
3. `npm run build` with `VITE_API_BASE_URL=/api/v1`
4. `aws s3 sync dist/ s3://$FRONTEND_S3_BUCKET --delete`
5. `aws cloudfront create-invalidation --paths "/*"`

**Backend: `backend-ci-cd.yml`** (runs on changes to `backend/**` or `k8s/**`)
1. `go vet` and `go test ./...`
2. `docker build`, tagged with the git commit SHA
3. Trivy image scan. Fixable HIGH and CRITICAL findings in OS packages fail the build; Go library findings are only reported
4. Push to ECR
5. Update `k8s/deployment.yaml` with the new image tag
6. `aws eks update-kubeconfig`, create or update the `backend-api-secrets` Secret, then `kubectl apply -f k8s/`
7. `kubectl rollout status deployment/backend-api`

```bash
gh workflow run "Frontend CI-CD" --ref main
gh workflow run "Backend CI-CD" --ref main
gh run watch
```

### Manual (scripts)

```bash
# Backend: test, build, scan, push, deploy
kubectl apply -f k8s/config.yaml        # first time only: Secret with MONGO_URI / JWT_SECRET_KEY (gitignored)
./scripts/deploy-backend.sh

# Frontend: build and upload
FRONTEND_S3_BUCKET=starttech-frontend-bucket-<account-id> \
CLOUDFRONT_DISTRIBUTION_ID=<distribution-id> \
./scripts/deploy-frontend.sh
```

---

## Kubernetes deployment details

| Setting | Value | Purpose |
|---|---|---|
| Replicas | 2 | Availability across nodes |
| Strategy | `RollingUpdate`, `maxSurge: 1`, `maxUnavailable: 0` | Old pods are removed only after new ones are ready |
| Readiness probe | `GET /health` | Checks MongoDB and Redis; a pod gets traffic only when both are reachable |
| Liveness probe | `GET /ping` | Process-only check, so a database outage doesn't restart healthy pods |
| `preStop: sleep 20` + `terminationGracePeriodSeconds: 40` | | Lets the ALB stop sending traffic to a pod before it shuts down, which prevents 502s during rollouts |
| Resources | 100m / 128Mi requests, 500m / 256Mi limits | |
| Service | `ClusterIP`, port 8080 → 8080 | |
| Ingress | class `alb`, group `starttech`, target type `ip` | Joins the ALB created by Terraform |

For zero-downtime rollouts, also enable ALB pod readiness gates on the namespace (one-time):
```bash
kubectl label namespace default elbv2.k8s.aws/pod-readiness-gate-inject=enabled
```

---

## Verifying the deployment

Run the health check script:
```bash
./scripts/health-check.sh
```
It checks the rollout status, that both pods are ready, the in-pod `/health` (MongoDB and Redis), the frontend through CloudFront, and the API through CloudFront.

Or check by hand:
```bash
CF=https://$(aws cloudfront list-distributions \
  --query "DistributionList.Items[?Origins.Items[?Id=='S3-Frontend']].DomainName | [0]" --output text)

curl -s -o /dev/null -w "%{http_code}\n" $CF/            # 200: React app from S3
curl -s -o /dev/null -w "%{http_code}\n" $CF/todos       # 200: SPA route rewrite
curl -s $CF/api/v1/health                                # {"cache":"ok","database":"ok"}
kubectl logs deploy/backend-api --tail=5                 # JSON log lines
```

---

## Rollback

```bash
./scripts/rollback.sh          # roll back to the previous revision
./scripts/rollback.sh 3        # roll back to revision 3
kubectl rollout history deployment/backend-api
```

A rollback changes the cluster only. `k8s/deployment.yaml` in git still points to the newer image, so the next pipeline run redeploys it. To make the rollback permanent, revert the offending commit on `main`.

To roll back the frontend, re-run the frontend workflow on an earlier commit, or revert the commit and push.

---

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| Pods in `CrashLoopBackOff`, logs say `could not connect to MongoDB` | Wrong `MONGO_URI`, or the NAT IP isn't on the Atlas allowlist (`tls: internal error`) | Fix the `MONGO_URI` secret or Atlas Network Access, then `kubectl rollout restart deployment/backend-api` |
| Logs say `Could not connect to Redis: dial tcp [::1]:6379` | `REDIS_ADDR` key missing from the `.env` ConfigMap | Check the `backend-api-dotenv` ConfigMap and the volume mount |
| Redis connection times out | ElastiCache security group doesn't allow the EKS nodes | Allow TCP 6379 from the cluster security group |
| `/api/v1/...` returns `index.html` | The backend returned a 404, and CloudFront's error rule turned it into `index.html` | Check the Ingress rewrite with `kubectl describe ingress backend-api` |
| Login "succeeds" but the page never moves on | API calls aren't reaching the backend, or the cookie domain is wrong | Run `curl $CF/api/v1/health` and check `COOKIE_DOMAINS` |
| 502s during a rollout | Pods terminate before the ALB deregisters them | Keep the `preStop` hook and enable readiness gates |
| `rollout status` times out | New pods never become ready | `kubectl logs <pod> --previous` and `kubectl describe pod <pod>` |
| `NoSuchDistribution` in the frontend pipeline | Stale `CLOUDFRONT_DISTRIBUTION_ID` after the infra was recreated | Update the secret |
| AWS CLI `ResourceNotFound` / `NotFound` errors | CLI pointed at the wrong region | `export AWS_DEFAULT_REGION=us-east-1` |

---

## Clean-up

Tear down in this order. The app's Ingress creates ALB target groups and security groups that Terraform doesn't track, and if they still exist, `terraform destroy` gets stuck deleting the VPC.

**1. Remove the application from the cluster**
```bash
kubectl delete -f k8s/ --wait=true
kubectl delete secret backend-api-secrets
kubectl get ingress -A          # only the Terraform base ingress should remain
```

**2. Stop the pipelines** (so a push doesn't deploy to a cluster that no longer exists)
```bash
gh workflow disable "Backend CI-CD"
gh workflow disable "Frontend CI-CD"
```

**3. Empty the S3 bucket and ECR repository.** Skip this if the infra sets `force_destroy` / `force_delete`.
```bash
aws s3 rm s3://starttech-frontend-bucket-<account-id> --recursive
aws ecr batch-delete-image --repository-name starttech-backend-api \
  --image-ids "$(aws ecr list-images --repository-name starttech-backend-api --query 'imageIds[*]' --output json)"
```

**4. Destroy the infrastructure** (from `starttech-infra`)
```bash
cd starttech-infra/terraform && terraform destroy
```
If it hangs on the base Ingress, remove the Ingress's finalizer:
```bash
kubectl patch ingress starttech-alb-base -p '{"metadata":{"finalizers":[]}}' --type=merge
```

**5. Check that nothing billable is left**
```bash
aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerName'
aws ec2 describe-nat-gateways --filter Name=state,Values=available --query 'NatGateways[].NatGatewayId'
aws ec2 describe-addresses --query 'Addresses[].PublicIp'
aws eks list-clusters
aws elasticache describe-cache-clusters --query 'CacheClusters[].CacheClusterId'
aws cloudfront list-distributions --query 'DistributionList.Items[].Id'
```
All of these should return empty lists.

**6. Outside AWS**
- Remove the NAT IP from Atlas Network Access.
- Delete the grader IAM user's access key and console password once grading is done:
  ```bash
  aws iam delete-access-key --user-name start-tech-grader --access-key-id <key-id>
  aws iam delete-login-profile --user-name start-tech-grader
  ```

### Redeploying later

After recreating the infrastructure, update these before pushing:
- `CLOUDFRONT_DISTRIBUTION_ID` secret
- `REDIS_HOST`, `COOKIE_DOMAINS` and `ALLOWED_ORIGINS` in `k8s/deployment.yaml`
- the NAT gateway IP in Atlas Network Access

Then re-enable the workflows (`gh workflow enable ...`) and run them.

---

## Security notes

- Secrets (`MONGO_URI`, `JWT_SECRET_KEY`) live only in GitHub Actions secrets and the Kubernetes Secret. `k8s/config.yaml` and `.env` files are gitignored.
- The S3 bucket is private. CloudFront reads from it through Origin Access Control.
- Container images are scanned with Trivy before they're pushed.
- The pods run as a non-root user (`appuser`, set in the Dockerfile).
