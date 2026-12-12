# DevOps Assessment: observable, securely deployed web service

A small FastAPI service taken from source to a containerised, scanned, deployed and monitored state:
Docker/Compose, GitHub Actions CI/CD, Terraform on AWS (EC2), Kubernetes (kind), a full
Prometheus/Grafana/Loki/Alloy/Node Exporter/cAdvisor stack, and a production-grade Bash health script.

> **Evidence still to add (marked `TODO-EVIDENCE` below):** final image size, dashboard screenshots,
> `kubectl rollout` output and the successful AWS deploy logs. These must be produced by running the stack,
> so they are left as clearly marked placeholders rather than invented.

## Repository layout

```
app/                    FastAPI service (/, /health, /metrics)
tests/                  unit tests (pytest)
Dockerfile              multi-stage, Alpine, non-root, HEALTHCHECK, OCI labels
docker-compose.yml      app (+ observability via `--profile monitoring`)
.github/workflows/      pr.yml, main.yml, deploy.yml
terraform/              EC2 stack (staging|production) + bootstrap/ (state bucket, ECR, GitHub OIDC)
k8s/                    Kustomize manifests (+ kind config)
monitoring/             Prometheus, Loki, Alloy, Grafana provisioning + dashboards (JSON)
scripts/                system_health.sh, deploy.sh (runs on EC2), systemd timer, cron
```

## Architecture

```mermaid
flowchart LR
  Dev[Developer] -->|PR| GH[GitHub]
  GH --> PR["PR checks: ruff, pytest+coverage, hadolint, shellcheck, build + Trivy (fail on CRITICAL)"]
  GH -->|merge to main| CI["Build multi-arch amd64+arm64, cache, tag semver-sha"]
  CI -->|OIDC, no static keys| ECR[(Amazon ECR)]
  CI -->|SSM Run Command| EC2["EC2 (staging, then production approval)"]
  ECR -->|pull via instance role| EC2
  EC2 -->|smoke test /health, auto-rollback| EC2
  EC2 -->|awslogs driver| CW[CloudWatch Logs]
  ECR -.->|kind load / pull| K8s["Kubernetes (kind): Deployment x2, HPA, Ingress"]

  subgraph Local observability  (docker compose --profile monitoring)
    App[app :8080 /metrics + JSON logs]
    NE[Node Exporter] --> P[Prometheus]
    CA[cAdvisor] --> P
    App -->|scrape| P
    App -->|stdout| D[(Docker)] --> AL[Alloy] --> L[Loki]
    P --> G[Grafana :3000]
    L --> G
  end
```

## Prerequisites

Docker + Compose v2, Python 3.12 (tests), `kind` + `kubectl` (Kubernetes), Terraform >= 1.10 and an AWS account (optional, Free Tier is enough), `shellcheck` (optional).

## 1. Run the app locally

```bash
cp .env.example .env            # set GRAFANA_ADMIN_PASSWORD
docker compose up -d --build    # app only
curl localhost:8080/            # {"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}
curl localhost:8080/health
curl localhost:8080/metrics | head
```

Configuration is environment-only: `PORT`, `LOG_LEVEL`, `APP_ENV`, `APP_VERSION`. Logs are one JSON object per line on stdout.
SIGTERM triggers uvicorn's graceful shutdown (stops accepting, drains in-flight requests, `stop_grace_period: 30s`).

### Tests

```bash
python -m venv .venv && source .venv/bin/activate
pip install -r requirements-dev.txt
ruff check . && ruff format --check .
pytest --cov=app --cov-report=term-missing
```

### Image size

```bash
docker build -t devops-task:1.0.0 . && docker images devops-task:1.0.0 --format '{{.Size}}'
```
`TODO-EVIDENCE:` final image size = ___ MB (paste the output; expect roughly 60-80 MB for Alpine + Python).

## 2. Observability stack

```bash
docker compose --profile monitoring up -d --build
open http://localhost:3000      # login with GRAFANA_ADMIN_USER / GRAFANA_ADMIN_PASSWORD from .env
```

Dashboards are provisioned from files (folder **DevOps Task**): **Application**, **Host**, **Containers**.
Data sources and dashboards are code, nothing is clicked together in the UI. Regenerate JSON with
`python3 monitoring/grafana/generate_dashboards.py`.

Generate some traffic and an error spike:

```bash
ENABLE_BOOM=true docker compose up -d app
for i in $(seq 1 200); do curl -s localhost:8080/ >/dev/null; curl -s localhost:8080/boom >/dev/null; done
```

| Dashboard | Screenshot |
|---|---|
| Application | `TODO-EVIDENCE:` `docs/app-dashboard.png` |
| Host | `TODO-EVIDENCE:` `docs/host-dashboard.png` |
| Containers | `TODO-EVIDENCE:` `docs/containers-dashboard.png` |

### Walkthrough: "An error spike appears on the Application dashboard. How do you find the cause?"

1. **Scope it** on the Application dashboard: the *Error rate* panel shows when it began, *Errors per second by path* shows which route, *Request rate by status* shows whether traffic changed. A spike on one path points to code, on all paths to the platform.
2. **Correlate with latency**: rising p95/p99 before the errors suggests saturation or a slow dependency; errors with flat latency suggest a fast-failing bug or bad deploy.
3. **Read the logs in the same view**: the *App error logs* panel (`{service="app", level="error"}`) is time-synced with the metrics. Zoom the time range on the spike and read the messages. `path`, `status`, `method` are structured metadata, so `{service="app", level="error"} | path="/boom"` narrows it further.
4. **Rule out resources**: open *Containers* (memory vs limit near 100% means OOM kills or restarts; CPU at the limit means throttling) and *Host* (disk full, CPU, network).
5. **Check change**: compare the spike start with the deploy time (image tag in the `version` field of `/`, container start time in cAdvisor, or the CI run).
6. **Decide**: bad release -> roll back (see Deployment & Rollback); resource saturation -> scale or raise limits; dependency failure -> escalate.

### Design of the logging pipeline (label choices)

Alloy discovers all containers through the Docker socket and attaches only **`container`** and **`service`** as stream labels. For the app's JSON logs it extracts **`level`** as a label (5 values, great for fast filtering). `path`, `status`, `method` are stored as **Loki structured metadata**, filterable at query time without creating a stream per value. Labels such as request path, status, or user/request IDs would explode stream cardinality and hurt Loki performance, which is why they are not labels.

### Alert rules and thresholds (`monitoring/prometheus/alerts.yml`)

| Alert | Condition | `for` | Reasoning |
|---|---|---|---|
| AppInstanceDown | `up{job="app"} == 0` | 1m | Scrape interval is 15s, so 1m tolerates a couple of missed scrapes/restarts but pages quickly for a real outage. |
| AppHighErrorRate | 5xx ratio > 5% **and** > 0.1 req/s | 5m | 5% is far above normal noise for a trivial service; the traffic floor avoids paging on 1 failure out of 2 requests; 5m filters blips. |
| AppHighLatencyP95 | p95 > 500ms | 10m | Warning level; sustained slowness is user-visible but rarely needs a 3am page. Longer `for` avoids flapping on percentile noise. |
| HostDiskUsageHigh | any real filesystem > 80% | 10m | 80% leaves headroom to act before 100%; slow-moving metric so 10m avoids transient spikes (e.g. image pulls). |
| HostHighCpu | host CPU > 90% | 15m | Short CPU bursts are normal; only sustained saturation matters. |
| ContainerMemoryNearLimit | working set > 90% of limit | 5m | The working set is what the OOM killer acts on; 90% gives time to react, 5m ignores GC/startup peaks. Limit must be > 0 (containers without limit are excluded). |

Rules are evaluated by Prometheus (visible at the Prometheus *Alerts* page through the internal network; routing to Slack/Discord via Alertmanager is listed under improvements).

### Security and host access for the stack

* Only **Grafana (3000)** and the **app (8080)** are published to the host. Everything else sits on the `monitoring` network, which is `internal: true`.
* Grafana admin credentials come from `.env` (`${VAR:?}` fails fast if missing). `.env` is git-ignored.
* All images are pinned to exact versions.
* **Node Exporter**: `pid: host` (process stats) and `/:/host:ro,rslave` (read-only host filesystem for disk metrics), no privileged mode.
* **cAdvisor**: `privileged: true` plus read-only mounts of `/`, `/sys`, `/var/run`, `/var/lib/docker` (needed to read cgroups and container metadata) and `/dev/kmsg`. It is the riskiest component, so it is network-isolated with no published port. On production hosts I would test dropping `privileged` in favour of explicit `cap_add`.
* **Alloy**: Docker socket mounted read-only. The socket is still powerful (read access leaks container metadata and logs), so on production a socket proxy or file-based log collection is preferable.
* On Docker Desktop (macOS/Windows) host metrics describe the Docker VM, not your laptop.

## 3. Linux automation: `scripts/system_health.sh`

```bash
scripts/system_health.sh                       # text report, appends to ./health_log.txt
scripts/system_health.sh --json --disk 80 --cpu 90 --mem 85
scripts/system_health.sh --help
echo $?                                        # 0 healthy, 1 warning, 2 critical, 3 usage error
```

* Collects CPU (1s `/proc/stat` sample), memory (`MemAvailable`-based), every mounted real filesystem, load average and top 5 processes by memory.
* Warning at the threshold, critical at threshold + `--crit-delta` (default 10 points); `[WARNING]`/`[CRITICAL]` lines go to stderr so JSON on stdout stays parseable.
* Log rotation: rotates at `--max-size` (default 1 MiB) keeping `--keep` (default 5) files.
* `set -euo pipefail`, passes `shellcheck` with no warnings, no dependency on `jq`.
* Optional (bonus): set `HEALTH_WEBHOOK_URL` (Slack/Discord compatible) to be notified on warning/critical.
* Scheduling: `scripts/systemd/system-health.{service,timer}` (every 5 min) or `scripts/system-health.cron`.

```bash
sudo install -m 0755 scripts/system_health.sh /usr/local/bin/
sudo cp scripts/systemd/system-health.* /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now system-health.timer
systemctl list-timers system-health.timer
```

## 4. Kubernetes (kind)

```bash
kind create cluster --name devops --config k8s/kind-config.yaml
docker build -t devops-task:1.0.0 . && kind load docker-image devops-task:1.0.0 --name devops

# ingress controller + metrics-server (needed by the HPA)
kubectl apply -f https://kind.sigs.k8s.io/examples/ingress/deploy-ingress-nginx.yaml
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
kubectl -n kube-system patch deploy metrics-server --type=json \
  -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'   # kind only

cp k8s/secret.env.example k8s/secret.env      # git-ignored; edit values
kubectl apply -k k8s
kubectl -n devops-task rollout status deploy/app
curl -H 'Host: devops-task.localtest.me' http://localhost:8081/health
# or without ingress: kubectl -n devops-task port-forward svc/app 8080:80
```

What's in `k8s/`: Deployment (2 replicas, `maxUnavailable: 0` / `maxSurge: 1`, liveness/readiness/startup probes on `/health`, requests/limits, non-root UID 10001, read-only root FS, all capabilities dropped, seccomp `RuntimeDefault`, `preStop` sleep + 30s grace period), Service, Ingress, ConfigMap, HPA (CPU 70%, 2-5 replicas).

**Secrets approach:** no Secret is committed. Kustomize's `secretGenerator` builds `app-secret` from the git-ignored `k8s/secret.env` at apply time. For real clusters see the EKS section.

### Zero-downtime rolling update and rollback

```bash
# terminal 1: continuous traffic, should show no failures during the rollout
while true; do curl -s -o /dev/null -w "%{http_code}\n" -H 'Host: devops-task.localtest.me' http://localhost:8081/health; sleep 0.2; done

# terminal 2: build "1.0.1", load it and roll out
docker build -t devops-task:1.0.1 --build-arg APP_VERSION=1.0.1 . && kind load docker-image devops-task:1.0.1 --name devops
kubectl -n devops-task set image deploy/app app=devops-task:1.0.1 APP_VERSION=1.0.1 2>/dev/null || true
kubectl -n devops-task set env deploy/app APP_VERSION=1.0.1
kubectl -n devops-task rollout status deploy/app
kubectl -n devops-task rollout history deploy/app

# roll back
kubectl -n devops-task rollout undo deploy/app
kubectl -n devops-task rollout status deploy/app
```
`TODO-EVIDENCE:` paste the real output of the commands above here (including terminal 1 showing only `200`s).

### What changes on EKS in production

* **Ingress:** AWS Load Balancer Controller (ALB) or ingress-nginx behind an NLB, TLS via ACM / cert-manager, ExternalDNS for records.
* **Secrets:** AWS Secrets Manager / SSM Parameter Store through External Secrets Operator or the Secrets Store CSI driver, with envelope encryption (KMS) for etcd; never `secret.env` files.
* **Identity:** IAM Roles for Service Accounts (IRSA) or EKS Pod Identity per workload, least-privilege, no node-wide credentials.
* **Scaling:** Karpenter or Cluster Autoscaler for nodes alongside the HPA; PodDisruptionBudgets and topology spread constraints across AZs.
* **Images:** pull from ECR with node role, admission policy (Kyverno/Gatekeeper) to require signed, scanned images.
* **Platform:** NetworkPolicies, Pod Security Admission `restricted`, managed node groups with Bottlerocket, kube-prometheus-stack or Amazon Managed Prometheus/Grafana, Argo CD or Flux for GitOps.

## 5. CI/CD (GitHub Actions)

**`pr.yml`** (every PR): ruff lint, pytest with coverage (fail under 80%, XML uploaded), hadolint, shellcheck, image build and **Trivy scan that fails on CRITICAL** (a HIGH/CRITICAL table is also printed for information).

**`main.yml`** (push to `main`): builds `linux/amd64` + `linux/arm64` with GitHub Actions layer cache (`type=gha`), tags each image `<VERSION>-<short-sha>` (semver from the `VERSION` file plus commit) and `sha-<short-sha>`, pushes to ECR using **GitHub OIDC** (no static keys), then calls `deploy.yml` for **staging**, then **production** (use GitHub Environment required reviewers for a manual approval gate).

**`deploy.yml`**: finds the instance by tag, runs `/opt/app/deploy.sh <image>` through **SSM Run Command**. The script pulls the image, swaps the container, polls `/health` (smoke test), and on failure **automatically restarts the previous image** and exits non-zero so the pipeline goes red.

### Required configuration (nothing is hard-coded)

| Where | Name | Value |
|---|---|---|
| Repo/Environment **variable** | `AWS_REGION` | e.g. `us-east-1` |
| Repo/Environment **variable** | `AWS_ROLE_ARN` | `ci_role_arn` output of `terraform/bootstrap` |
| Repo/Environment **variable** | `ECR_REPOSITORY` | `devops-task` |
| GitHub **Environments** | `staging`, `production` | add required reviewers to `production` |

No AWS secrets are needed because authentication is by OIDC. The IAM trust policy only accepts tokens from this repo's `main` branch or its `staging`/`production` environments.
Immutable ECR tags mean re-running the *build* for the same commit fails by design; re-run only the failed deploy job instead.
`TODO-EVIDENCE:` link a successful workflow run or screenshot of the deploy job here.

## 6. Terraform (AWS)

```bash
# one-time bootstrap: state bucket, ECR repo, GitHub OIDC role (local state)
cd terraform/bootstrap
terraform init
terraform apply -var state_bucket_name=<unique-bucket> -var github_repo=<owner>/<repo>

# per environment (same code, different tfvars + state key)
cd ..
# edit envs/*.backend.hcl (bucket) and envs/*.tfvars (ecr_repository_url)
terraform init -backend-config=envs/staging.backend.hcl
terraform plan  -var-file=envs/staging.tfvars
terraform apply -var-file=envs/staging.tfvars
# switching environment: terraform init -reconfigure -backend-config=envs/production.backend.hcl

terraform destroy -var-file=envs/staging.tfvars     # clean up after testing
```

What it creates: EC2 (AL2023, IMDSv2 required, encrypted gp3 root) in the default VPC; a security group exposing only the app port (no SSH, access through SSM); an IAM role with SSM core, ECR **pull-only** on the one repository, and `logs:CreateLogStream/PutLogEvents` on one log group; a CloudWatch log group with explicit retention; user-data that installs Docker and drops `deploy.sh`. Containers log through Docker's `awslogs` driver. State lives in S3 (versioned, encrypted, private) with **S3-native locking** (`use_lockfile`, Terraform >= 1.10), so no DynamoDB table.
`TODO-EVIDENCE:` add `terraform plan` output and a screenshot/log of a successful apply.

## Design decisions

* **Alpine vs distroless:** distroless is smaller and has no shell, but only offers rolling tags (digest pinning is needed for reproducibility) and makes debugging harder. I chose `python:3.12.8-alpine3.21`, a fully versioned, verifiable pin, in a multi-stage build so build tooling never reaches the final image. Moving to distroless pinned by digest is a straightforward hardening step.
* **Base image pinning:** exact version tags (`3.12.8-alpine3.21`). Production would add digest pinning maintained by Renovate/Dependabot.
* **FastAPI + prometheus_client:** minimal dependencies, route-template metric labels (bounded cardinality, unknown paths collapse to `unmatched`).
* **EC2 vs ECS vs EKS:** the brief calls for a single simple target, so EC2 + Docker minimises cost and moving parts. ECS Fargate would be my next step (no host patching, native rolling deploys); EKS only pays off with many services or a platform team (see the EKS notes above).
* **Deploy mechanism:** SSM Run Command instead of SSH removes inbound port 22 and SSH keys entirely.
* **Tagging:** `<semver>-<sha>` is human-readable and traceable to a commit; ECR tags are immutable; `latest` is never deployed.
* **Secrets:** none in git; OIDC for CI; instance role for AWS access; Kustomize generator from an ignored file locally.
* **Logs:** low-cardinality labels, rest as structured metadata (see above).
* **Terraform layout:** one stack + tfvars/backend files per environment avoids workspaces' hidden state; bootstrap is separate so the state bucket is not managed by the state it stores.

## Deployment & rollback strategy

1. PR must pass lint, tests, hadolint, shellcheck and the CRITICAL-vulnerability gate.
2. Merge to `main` builds and pushes an immutable multi-arch image.
3. Staging deploys automatically; the smoke test on `/health` decides success.
4. Production requires approval, then the same artifact (same image tag, never rebuilt) is deployed.
5. **Rollback:** automatic on failed smoke test (`deploy.sh` restores the previous image). Manual: re-run the deploy workflow with an earlier image tag, or on the host `deploy.sh <previous-image>`. Kubernetes: `kubectl rollout undo deploy/app`.

## Security considerations

* **Secrets:** no static keys, GitHub OIDC with a repo/branch-scoped trust policy, instance profile for AWS APIs, `.env`/`secret.env`/tfstate git-ignored.
* **Images:** non-root user (UID 10001), read-only root filesystem at runtime, all capabilities dropped, `no-new-privileges`, Trivy gate on CRITICAL, ECR scan-on-push, SBOM/signing listed under improvements.
* **IAM:** separate CI and instance roles; ECR pull-only and a single log group for the instance; SSM `SendCommand` limited to instances tagged `Project=devops-task`.
* **Network:** only the app port is open; no SSH; IMDSv2 enforced; monitoring components on an internal Docker network, only Grafana published.
* **Supply chain:** pinned base images, pinned dependencies and action versions (pin actions by SHA in production).

## Rough monthly AWS cost (us-east-1, on-demand, approximate)

| Item | Staging | Production |
|---|---|---|
| EC2 (t3.micro ~ $7.6 / t3.small ~ $15.2) | ~$7.6 (free for 12 months on Free Tier) | ~$15.2 |
| EBS gp3 (12 GB / 20 GB) | ~$1.0 | ~$1.6 |
| CloudWatch Logs (low volume) + retention | ~$1 | ~$2-5 |
| ECR storage (shared, lifecycle keeps 20 images) | ~$0.5 | |
| S3 state + data transfer | ~$1 | ~$2-5 |
| **Total** | **~$10 (~$3 with Free Tier)** | **~$22-30** |

Add ~$17-20/month for an ALB and a second instance for high availability. Check the AWS Pricing Calculator for exact numbers.

## What I would improve with more time

Alertmanager with Slack/Discord routing; kube-prometheus-stack on the cluster; OpenTelemetry + Tempo tracing; Helm chart with staging/prod values; Cosign signing and SBOM (syft) in CI; Ansible hardening; digest-pinned/distroless image; Renovate; ALB + ACM TLS and an ASG across two AZs; blue/green or canary on ECS/EKS; integration tests in CI (compose up + smoke); Terraform linting (tflint/tfsec/checkov) and a `plan` check on PRs; pin GitHub Actions by commit SHA.

## AI usage

I used an AI assistant (Claude by Anthropic) to draft the code and configuration in this repository, then reviewed it. I can explain every part of the submission. Anything marked `TODO-EVIDENCE` was produced by running the stack myself.
