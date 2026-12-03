# Pingboard — DevOps learning project

## What this is
An uptime monitor with public status pages. Users register URLs, checkers ping
them every minute from several AWS regions, results go through SQS to workers
on Kubernetes, which store them in Postgres and send alerts when a site is down.

The infrastructure is deliberately bigger than the product needs: the real goal
is for me to LEARN Docker, GitHub Actions, Terraform, Kubernetes (EKS), Lambda,
Ansible and observability by building it myself.

## Architecture (target)
- API service (Python/FastAPI) in Docker, on EKS
- Dashboard + status pages: static site on S3 + CloudFront
- Checkers: Lambda, triggered by EventBridge every minute, in 3 regions
- Results queue: SQS → worker pods (autoscale on queue depth) → RDS Postgres
- Alerts: SNS / SES
- All AWS resources in Terraform (remote state in S3), no console clicking
- CI/CD: GitHub Actions, AWS access via OIDC (no stored keys)
- Ansible configures an EC2 box running Prometheus + Grafana

## Build phases
1. Local: API + checker in Docker Compose
2. GitHub + CI: tests and image builds on every PR
3. Terraform: VPC, RDS, S3, ECR; frontend on CloudFront
4. Kubernetes: kind locally, then EKS; Helm, autoscaling
5. Lambda: checkers in 3 regions, results via SQS
6. Ansible: Prometheus + Grafana EC2 box
7. Full CD: auto-deploy on merge, staging + prod
8. Break it: chaos testing, watch the alerts
- IAM is a learning goal: from Phase 3 on, every component gets its own least-privilege role, and explain each policy


## How to work with me
- I'm learning. Before writing code, explain the plan and the concepts involved.
- Work in small steps. After each step, stop and tell me what to run to verify it.
- Explain any new tool, command or config the first time it appears.
- Prefer simple, standard, well-documented approaches over clever ones.
- Never run `terraform apply`, create AWS resources, or do anything that costs
  money without asking me first. Always mention the expected cost.
- Keep a `docs/progress.md` log: what was built in each phase, and why.

## About my setup
- Ubuntu VM in VirtualBox, VS Code
- I already have a Terraform project (EC2 on AWS) at ./devopsscripts and an Ansible
  project for local VMs at ./ansible. Reuse their conventions where sensible.





## Phase 1 scope (keep it lean: the app is just a vehicle for DevOps)

Language: Python 3 + FastAPI. Use boto3 for the queue. No user accounts or auth.

Containers (one `docker compose up` starts everything):
- **postgres**: named volume, healthcheck
- **api** (FastAPI): CRUD for monitors, check history per monitor,
  `/status` (public summary), `/health`
- **checker** (Python loop, every 60s, configurable): reads monitors,
  pings each URL, sends a result to the queue. Check logic is a plain
  function `check_url(url) -> result` so it can become a Lambda in Phase 5.
- **queue**: ElasticMQ (SQS-compatible), so the same boto3 code works with
  real SQS later by changing only the endpoint URL env var
- **worker** (Python): reads results from the queue, saves them to Postgres,
  logs an "ALERT" line when a monitor goes from up to down.
  Must work with `--scale worker=3`.
- **dashboard**: a single static HTML page served by nginx: list of monitors
  with up/down status and an "add URL" form (moves to S3 + CloudFront in Phase 3)
- **target**: a dummy nginx site to monitor; stopping it simulates an outage

checker and worker share one Docker image with different start commands.

Database tables:
- monitors (id, name, url, created_at)
- checks (id, monitor_id, checked_at, status_code, response_ms, is_up)

Docker practices to use and explain: multi-stage Dockerfile, slim base image,
non-root user, .dockerignore, healthchecks with
`depends_on: condition: service_healthy`, `.env` file for config.

Rules (they save rewrites in later phases):
- All config via environment variables (DB URL, queue URL, interval); nothing hard-coded
- Containers hold no state: all data lives in Postgres or the queue
- Logs go to stdout

Done when:
- `docker compose up` starts everything cleanly
- A URL added in the dashboard shows check results within ~1 minute
- `docker compose stop target` turns it red and the worker logs an ALERT
- `docker compose up --scale worker=3` works, with the workers sharing the queue