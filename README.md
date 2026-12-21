# Pingboard

[![CI](https://github.com/claudiutatulea/pingboard/actions/workflows/ci.yml/badge.svg)](https://github.com/claudiutatulea/pingboard/actions/workflows/ci.yml)

**Status:** phases 1–6 complete: the app runs on kind locally and on EKS
(RDS, SQS, per-pod IAM roles), the public dashboard reaches it through
CloudFront and an ALB, workers autoscale on queue depth, the checks run every
minute as Lambda functions in 3 AWS regions (Ireland, N. Virginia, Singapore),
a monitoring box configured by Ansible runs Prometheus and Grafana (app,
AWS services, the box itself), and the whole AWS environment goes up and down
with one command each. Next: phase 7 (continuous delivery). See
[Progress](#progress).

**Cost:** the AWS dev environment (EKS included) is created for a working
session and destroyed afterwards: about $0.30/hour while up (the Lambda
checkers stay inside the free tier), ~20 minutes to build and ~7 to tear down,
under $1/month when torn down, with a $25/month budget alarm.

An uptime monitor: you register URLs, checkers ping them every minute, the
results flow through a queue to workers that store them and raise an alert when
a site goes down.

**The app is deliberately small. The point of this project is everything around
it:** containers, CI/CD, infrastructure as code on AWS, Kubernetes, serverless,
configuration management and observability, built step by step in 8 phases,
each one working and documented before the next one starts.

The full engineering log (every step, every decision and why, every gotcha hit
along the way) is in **[docs/progress.md](docs/progress.md)**.

## Architecture

```mermaid
flowchart LR
    user([Browser]) --> cf[CloudFront<br/>custom domain + HTTPS]
    cf -->|static page| s3[(S3<br/>dashboard)]
    cf -->|/api/*| api
    subgraph eks [Kubernetes: EKS]
        api[API<br/>FastAPI]
        worker[Workers<br/>autoscaled on queue depth]
    end
    checker[Checkers<br/>Lambda, 3 regions] -->|monitor list<br/>public API| cf
    checker -->|results| sqs[[SQS]]
    sqs --> worker
    api --> rds[(RDS Postgres)]
    worker --> rds
    worker -->|site down| alert[Alerts<br/>SNS / SES]
    subgraph box [Monitoring box: EC2, configured by Ansible]
        prom[Prometheus<br/>+ exporters] --> grafana[Grafana]
    end
    prom -->|/api/metrics, probes| cf
    prom -->|YACE| cw[(CloudWatch)]
```

This is the target. Locally the same services run in Docker Compose or on a
kind cluster, with ElasticMQ standing in for SQS: only the endpoint URL changes.
The monitoring box is reached only through an SSH tunnel.

## Progress

| Phase | Topic | Status |
|---|---|---|
| 1 | Local stack in Docker Compose | ✅ Done |
| 2 | GitHub Actions CI: lint, tests, image builds + scans, smoke test | ✅ Done |
| 3 | Terraform on AWS: VPC, RDS, ECR, S3 + CloudFront, OIDC for CI | ✅ Done |
| 4 | Kubernetes: kind locally, then EKS; Helm, autoscaling | ✅ Done |
| 5 | Lambda checkers in 3 regions, results via SQS | ✅ Done |
| 6 | Ansible: Prometheus + Grafana monitoring server | ✅ Done |
| 7 | Continuous delivery: auto-deploy on merge, staging + prod | Planned |
| 8 | Chaos testing: break it, watch the alerts | Planned |

### Phase 1: Local stack in Docker Compose ✅
Seven services start with one `docker compose up`: Postgres, the API, the
queue, the checker, the workers, the dashboard and a dummy target site.
- Multi-stage Dockerfiles on slim base images, running as a non-root user
- Healthchecks, with services starting only when their dependencies are healthy
- All configuration through environment variables; containers hold no state
- Checker and worker share one image with different start commands
- Workers scale horizontally (`--scale worker=3`): idempotent writes and row
  locking give exactly one alert per outage, even with several workers
- Failed messages go to a dead-letter queue instead of being retried forever

### Phase 2: CI with GitHub Actions ✅
Every pull request is linted, tested, built, scanned and smoke-tested, and
`main` accepts only green PRs.
- Every CI stage is a script in `scripts/`, so it runs the same locally and in CI
- Lint: ruff (Python), hadolint (Dockerfiles), shellcheck, actionlint; later
  also Terraform and the Helm chart
- Unit tests against a real Postgres service container
- Image scanning with Trivy, failing on fixable critical CVEs; the first scan's
  high-severity findings were fixed by shipping images without a package installer
- Smoke test: the whole stack in Compose, end to end, including a simulated outage
- Branch protection (required checks, no direct pushes); actions pinned to
  commit SHAs; Dependabot with rules learned from its first, wrong PRs

### Phase 3: Terraform on AWS ✅
All AWS resources are in Terraform, split into stacks by lifecycle, and the dev
environment is **destroyed after every session** and recreated from nothing.
- `bootstrap` (permanent): state bucket with S3-native locking, budget alarm,
  GitHub OIDC provider
- `shared`: ECR repositories; CI pushes images on merge through **OIDC**, with
  no AWS keys stored in GitHub, using a role only `main` can assume
- `dev`: VPC across 2 availability zones with no NAT gateway (to save cost),
  RDS Postgres in private subnets with its password managed in Secrets
  Manager, the dashboard on private S3 behind CloudFront, a custom domain
  with an ACM certificate validated through DNS
- **IAM least privilege**: the Terraform user can only create roles under a
  permissions boundary; its permissions were audited with the IAM policy
  simulator, which found and removed two paths to admin
- Drill: destroy and recreate the whole dev stack twice in a row, with a
  read-only check script verifying it each time (about 5 minutes each way)

### Phase 4: Kubernetes ✅
**Done (kind, local):**
- Kubernetes tools installed at pinned versions with SHA-256 checksum
  verification; a 3-node kind cluster
- Postgres as a StatefulSet with a persistent volume; the queue, the API,
  the checker, 3 workers, the dashboard and the target as Deployments
- Readiness and liveness probes, resource requests and limits, hardened pods
  (non-root, read-only filesystem, all Linux capabilities dropped)
- **Helm chart** with one values file per environment, `helm rollback`, and
  image tags taken from the git commit
- Chart linting: `helm lint` plus kubeconform against the Kubernetes 1.37
  schemas (catches typos that `helm lint` misses)
- CI job that creates a kind cluster, installs the chart and runs the outage test

**Done (EKS, AWS):**
- EKS cluster in Terraform: managed nodes, managed add-ons, access entries,
  and an upgrade policy that avoids paying for extended support
- The same Helm chart and the same CI-built images from ECR, with RDS and SQS
  replacing the in-cluster database and queue
- **EKS Pod Identity**: one IAM role per component (the checker may only send
  to the queue, the worker only receive and delete, the API gets no AWS access),
  verified by trying forbidden actions from inside each pod
- The database password synced from AWS Secrets Manager by External Secrets
  Operator, never stored in the repo or in Helm
- **Public entry:** CloudFront sends `/api/*` to an ALB that only accepts
  CloudFront's IP ranges; the AWS Load Balancer Controller keeps the ALB's
  target group filled with the API pods, using a custom policy that can only
  register targets in that one group
- **Autoscaling with KEDA:** 1 to 5 workers, depending on how many results
  wait in SQS. Tested by flooding the queue: 20,000 messages → 5 workers →
  queue empty → back to 1, every message saved exactly once. KEDA's own IAM
  role can read the queue's message count and nothing else
- **One command each way:** `dev-up.sh` (plan, confirm, apply, deploy, about
  23 checks including an end-to-end one through the public API) and
  `dev-down.sh` (destroy, then verify nothing billable is left). Drilled
  twice: ~15 minutes up, ~7–9 down

### Phase 5: Lambda checkers in 3 regions ✅
Every minute, a Lambda function in **Ireland, N. Virginia and Singapore** checks
every monitor and sends the results to the one SQS queue in Ireland; the
workers on EKS store them and alert **per region**.
- Results carry their region; up/down is judged per monitor **and region**, so
  an outage seen from 3 regions gives 3 alerts (each names its region) and a
  site down from one region only alerts there
- One shared "check every monitor once" function: the checker container loops
  over it (Compose, kind), the Lambda handler calls it once per invocation
- Zip package built reproducibly (byte-identical for the same code, so
  Terraform only redeploys real changes) and tested in AWS's own Lambda image
  locally and in CI
- A **Terraform module** per region (function, log group with retention,
  EventBridge Scheduler schedule), called 3 times with **provider aliases**
- **IAM**: the function may only send to the queue and write its own logs; the
  scheduler may only invoke the 3 checker functions (with a confused-deputy
  guard); both checked in the IAM policy simulator
- A public test target behind CloudFront, since the Lambdas run outside the
  cluster; `/status` and the dashboard show each monitor's result per region
- Outage test on AWS: the target down → one ALERT from each of the 3 regions
  within 44 seconds, then one RECOVERED each
- `dev-up.sh` / `dev-down.sh` cover all 3 regions, including the leftover check

### Phase 6: Monitoring with Ansible, Prometheus and Grafana ✅
A small EC2 box (ARM, Ubuntu LTS) created by Terraform and configured by
**Ansible**, running Prometheus, Grafana and three exporters.
- The API serves `/metrics` (Prometheus format, computed from the database):
  every monitor's up/down, response time and latest result, per region
- **Ansible roles** written from scratch: `common`, `node_exporter`,
  `blackbox_exporter`, `yace`, `prometheus`, `grafana`. Binaries pinned and
  checked against SHA-256; configs validated before they're installed
  (`promtool`, `--config.check`, `verify-config`); handlers restart or reload
  only what changed; every second run reports **0 changed**
- Developed against a local VM first, then the same playbook on AWS through
  the **aws_ec2 dynamic inventory** (the box is found by its tags)
- **Grafana** from its signed apt repository, version pinned and held; data
  source and 3 dashboards **provisioned as code** (Pingboard per monitor and
  region, AWS services, the box); admin password from an environment
  variable, never in the repo
- **YACE** turns CloudWatch metrics into Prometheus metrics: SQS and its DLQ,
  the Lambdas in 3 regions, the ALB, RDS
- **Security**: no open port but SSH, and SSH only from the admin's current IP
  (looked up at plan time, never committed); Grafana and Prometheus only
  through an SSH tunnel; IMDSv2 required; the box's role may only read
  CloudWatch metrics, in our 3 regions (checked in the IAM policy simulator)
- Outage test: the target down → 3 regional ALERTs within 33 s, red on the
  Grafana dashboard, and the ALB's own 5xx a few minutes later via CloudWatch
- `dev-up.sh` runs the playbook and `check-dev.sh` checks the box (all
  targets UP, Grafana healthy, ports closed); drilled twice: ~19–22 minutes
  up, ~6½–7½ down

### Phases 7–8: planned
Automatic deploys to staging and production on merge; and finally chaos
testing to prove the alerting works.

## Principles
- **Destroyable by design**: every environment comes up and goes down with one
  command each, repeatedly. Nothing is created by clicking in the console.
- **Least privilege everywhere**: per-component IAM roles, per-pod settings
  and secrets, private subnets, OIDC instead of stored keys.
- **Same artifacts everywhere**: one image per git commit, one Helm chart with
  a values file per environment.
- **Cost-aware**: no NAT gateway, budget alarms, and the paid resources exist
  only while they are in use.
- **Everything pinned**: base images, tools, GitHub Actions and Kubernetes
  versions, so builds are reproducible.

## Repository layout

| Folder | What it holds |
|---|---|
| `api/` | FastAPI service: monitors CRUD, check history, `/status`, `/health` |
| `jobs/` | One image, two commands: the **checker** (pings URLs) and the **worker** (saves results, alerts); the checker also runs as a Lambda function |
| `dashboard/` | Static HTML page, served by nginx locally and by S3 + CloudFront on AWS |
| `target/` | Dummy site to monitor (stop it to simulate an outage) |
| `queue/` | ElasticMQ config (local SQS stand-in) |
| `infra/` | Terraform stacks: `bootstrap`, `shared`, `dev`; `modules/checker-region` (one region's Lambda checker) |
| `charts/pingboard/` | Helm chart, with `values-kind.yaml` and `values-eks.yaml` |
| `ansible/` | The monitoring box: roles, playbook, local and AWS (dynamic) inventories |
| `k8s/` | kind cluster definition |
| `scripts/` | Every CI and ops step as a script: lint, test, build, scan, publish, deploy, smoke tests, checks |
| `.github/` | CI workflow and Dependabot config |
| `docs/` | [progress.md](docs/progress.md): the step-by-step engineering log |

## Run it yourself

**Docker Compose** (needs Docker):
```bash
cp .env.example .env
docker compose up                       # dashboard: http://localhost:8081
docker compose stop target              # simulate an outage → ALERT in the worker logs
```

**Kubernetes on kind** (needs Docker; tools: `bash scripts/install-k8s-tools.sh`):
```bash
kind create cluster --config k8s/kind-cluster.yaml
bash scripts/kind-deploy.sh             # build, load and helm install
kubectl -n pingboard port-forward svc/dashboard 8082:8080   # http://localhost:8082
```

**The AWS environment** (needs AWS credentials and Terraform; costs about
$0.30/hour while up, both scripts ask before changing anything):
```bash
source .venv/bin/activate               # Ansible and the Lambda build come from it
export GRAFANA_ADMIN_PASSWORD=$(openssl rand -hex 16)
bash scripts/dev-up.sh                  # Terraform apply + deploy to EKS + Ansible + checks
$(terraform -chdir=infra/dev output -raw monitoring_tunnel)   # then Grafana: http://localhost:3001
bash scripts/dev-down.sh                # destroy + leftover check
```

**The checks CI runs:**
```bash
bash scripts/lint.sh
bash scripts/smoke-test.sh              # Compose, end to end
bash scripts/kind-smoke-test.sh         # Kubernetes, end to end
bash scripts/build-lambda.sh && bash scripts/lambda-local-test.sh   # the Lambda zip, in AWS's Lambda image (needs Compose up)
```
