# Progress log

What was built in each phase, and why.

---

## Phase 1 — Local: everything in Docker Compose

### Step 0 — Prerequisites (2026-12-03)
- Installed `docker-compose-v2` (Ubuntu's package, matching the Ubuntu `docker.io` engine).
- Added my user to the `docker` group so Docker works without `sudo`
  (note: this is effectively root access; fine on a personal VM).
- Created the git repo and `.gitignore`. Terraform state/plan files and `.env`
  are ignored from day one, so secrets can't be committed by accident.

### Step 1 — Project skeleton (2026-12-04)
- One folder per container that we build ourselves: `api/`, `jobs/`, `dashboard/`, `target/`.
  Postgres and ElasticMQ use official images, so they need no folder.
- `jobs/` is a single image for both the checker and the worker (same code
  base, different start command). Fewer images to build, scan and push.
- `.env.example` documents every setting; the real `.env` is git-ignored.
  **Why:** all config comes from environment variables, so the same image runs
  locally, on Kubernetes and on AWS just by changing env vars.
- Queue endpoint uses boto3's standard `AWS_ENDPOINT_URL_SQS` variable: set it
  to ElasticMQ locally, leave it unset on AWS. No code change between the two.

### Step 2 — API without a database (2026-12-04)
- FastAPI app in `api/app/`: `/health`, monitors CRUD, `/monitors/{id}/checks`
  (history, newest first) and `/status` (public summary, latest result per monitor).
- Pydantic models validate input (bad URLs get a 422 automatically).
- Storage is an in-memory dict in `store.py`, isolated behind plain functions,
  so step 4 swaps only that file for Postgres.
- 7 pytest tests using FastAPI's `TestClient` (no server needed).
- Two requirements files: `requirements.txt` (goes in the image) and
  `requirements-dev.txt` (tests; local + CI only). **Why:** smaller, safer image.
- Versions are pinned (`==`) so builds are reproducible: the same code gives the
  same image today and in three months.

### Step 3 — API Docker image (2026-12-04)
- `api/Dockerfile`, multi-stage: `builder` installs packages into `/opt/venv`,
  `runtime` copies only that venv + `app/`. Build leftovers never reach the final image.
- `python:3.14-slim` base (~180 MB vs ~1 GB for the full image); final image ~255 MB.
- Runs as `appuser` (UID 10001), not root: limits damage if the app is compromised.
- Layer order: requirements → `pip install` → code, so code edits rebuild in seconds.
- `.dockerignore` keeps tests, caches and `.env` out of the build context and image.
- `HEALTHCHECK` calls `/health` with Python's urllib (slim has no curl).
  Note: Kubernetes ignores this and uses its own probes (Phase 4).
- `CMD` in exec form so uvicorn is PID 1 and shuts down cleanly on `docker stop`.
- Installed `docker-buildx` so builds use BuildKit instead of the deprecated legacy builder.

### Step 4 — Postgres + first docker-compose.yml (2026-12-04)
- `docker-compose.yml` runs `postgres` (18-alpine) and `api`.
- Postgres data lives in the named volume `pgdata`: survives `docker compose down`
  (only `down -v` deletes it). The containers themselves hold no state.
- `postgres` healthcheck (`pg_isready`) + `depends_on: condition: service_healthy`:
  the API starts only once the DB accepts connections.
- Each service gets only the env vars it needs (explicit `environment:`, not a
  shared `env_file`): least privilege, same idea as IAM later.
- Ports bound to `127.0.0.1`: reachable from the VM only, not the LAN.
- `store.py` now uses psycopg 3 + a connection pool, with plain SQL (no ORM).
  Values always go through `%s` placeholders, never f-strings (SQL injection).
- Schema in `api/app/schema.sql`, applied at startup with `CREATE ... IF NOT EXISTS`
  (safe to repeat). **Later:** switch to a migration tool (Alembic) when we
  first need to *change* an existing table.
- Tests run against real Postgres in a separate `pingboard_test` database,
  created automatically by `tests/conftest.py`, so they never wipe real data.
- **Gotcha hit:** an `export DATABASE_URL=...localhost...` left in the shell (for
  the tests) overrode `.env`, because Compose gives shell variables priority over
  `.env`. The api container then looked for Postgres at its own `localhost` and
  exited. Fix: `unset DATABASE_URL`; pass test vars inline (`VAR=... pytest`)
  instead of exporting. Check what Compose will really use with `docker compose config`.

### Step 5 — Checker + queue (2026-12-04)
- `queue` service: ElasticMQ (`softwaremill/elasticmq-native:1.7.1`, pinned),
  speaks the SQS API. `queue/elasticmq.conf` creates the `check-results` queue at
  startup (visibility timeout 30s) and enforces real SQS limits.
- `jobs/` image (multi-stage, slim, non-root, same pattern as the API). Default
  CMD runs the checker; the worker will reuse the image with another `command:`.
- `check_url(url, timeout)` in `jobs/app/check.py`: pure function, no queue/loop
  code, so it can become a Lambda in Phase 5. "Up" = HTTP 2xx/3xx within the
  timeout (redirects followed). 5 unit tests fake HTTP with `httpx2.MockTransport`.
- `checker.py` loop: fetch monitors **from the API** (not from Postgres, so the
  checker never gets DB credentials: least privilege; Lambdas in other regions
  will only need HTTPS access), check each URL, send one JSON message per
  result to SQS with boto3, then sleep the rest of the interval.
- If the API is down, the checker logs an error and retries next round instead of crashing.
- Handles SIGTERM: a process running as PID 1 in a container ignores SIGTERM
  unless it installs a handler, so without it `docker stop` would wait 10s and SIGKILL.
- Logs explicitly to stdout (Python's logging defaults to stderr).
- Note: ElasticMQ keeps messages in memory; restarting `queue` loses unread
  messages. Fine for a local stand-in; real SQS stores them durably.
- Changed the API port to `"8000:8000"` (all interfaces) to reach it from the host
  via the VirtualBox host-only network (http://192.168.56.9:8000). Safe because
  host-only is reachable only from the host. Caveats: Docker-published ports
  bypass `ufw`, and the API has no auth, so don't do this on a bridged network.

### Step 6 — Worker (2026-12-04)
- `jobs/app/worker.py` (same image as the checker, `command: python -m app.worker`):
  long-polls SQS (10 messages, 10s wait), saves each result to `checks`, and
  deletes the message **only after** the DB commit. A crash in between means
  the message is redelivered, never lost.
- SQS is **at-least-once**: duplicates happen. The worker is idempotent thanks to
  a unique index on `checks(monitor_id, checked_at)` + `INSERT ... ON CONFLICT DO NOTHING`.
- `SELECT ... FOR UPDATE` on the monitor row: workers take turns per monitor, so
  with 3 workers an up→down change still gives exactly one ALERT.
- ALERT (WARNING) on up→down, RECOVERED on down→up, logged only after COMMIT.
  A monitor whose *first* result is down doesn't alert (no transition).
- Dead-letter queue `check-results-dlq`: a message failing 5 times is moved there
  instead of being retried forever (poison message).
- Survives the queue or DB going away: logs, waits 5s, reconnects.
- `stop_grace_period: 15s` because a stop is noticed only after the 10s long-poll.
- Compose: only `checker` builds `pingboard-jobs`; `worker` uses it with
  `pull_policy: never`. (Both building the same image name in parallel collided.)
- No `ports`/`container_name` on the worker, so `--scale worker=3` works. Verified:
  3 workers shared the batches, and stopping a target gave exactly one ALERT.
- First schema change: the index became unique (`DROP INDEX IF EXISTS` + new index).
  Next change of this kind → introduce Alembic.
- API logs now go to stdout (`api/logging.json` = uvicorn's default with stdout).
- Checker/worker share `jobs/app/common.py` (stdout logging, SIGTERM handling).
- 7 worker tests against a real Postgres (`pingboard_jobs_test`); skipped if no DATABASE_URL.
- Gotcha: editing a bind-mounted config file (elasticmq.conf) doesn't make Compose
  recreate the container. Use `docker compose up -d --force-recreate queue`.

### Step 7 — Dashboard + target (2026-12-07)
- `dashboard`: one static `index.html` (plain JS, no build step) served by
  `nginxinc/nginx-unprivileged:1.30-alpine` (official nginx running as non-root,
  hence port 8080 inside the container). Lists monitors with UP/DOWN/pending,
  "Add URL" form, delete buttons; refreshes every 10s.
- **Reverse proxy** in `dashboard/nginx.conf`: the browser calls `/api/...` on the
  dashboard, nginx forwards to `http://api:8000/`. Same origin → no CORS, and no
  API address hard-coded in the page. CloudFront will do the same routing in Phase 3.
- Page builds table cells with `textContent`, never `innerHTML` (no XSS from monitor names).
- Published on host port **8081** (`8081:8080`): port 8080 on the VM is already
  taken by another program. Open http://192.168.56.9:8081 from the host.
- `target`: same nginx image, one page, no published ports. Monitor it as
  `http://target:8080/` (Compose service name; only containers can resolve it).
- Config files and pages are bind-mounted read-only; no custom images needed.

### Phase 1 — done (2026-12-07)
All "Done when" checks passed:
- `docker compose up` starts all 7 services (postgres, api, queue, checker,
  worker, dashboard, target); the healthchecks gate the start order.
- Target added via the dashboard API → UP (6 ms) after the next round.
- `docker compose stop target` → DOWN in the dashboard + one `ALERT` from the worker.
- `docker compose up --scale worker=3` → batches spread over all 3 workers;
  restarting the target gave exactly one `RECOVERED`.
- Gotcha: the dashboard was "unhealthy" while serving fine. The healthcheck used
  `localhost`, which resolves to IPv6 `::1` in the container, but nginx's
  `listen 8080;` is IPv4 only. Healthcheck now uses `127.0.0.1`.

---

## Phase 2 — GitHub + CI

Plan:
- [x] 1. CI scripts in `scripts/` (lint, unit tests, Docker build), run locally first
- [x] 2. Workflow `.github/workflows/ci.yml`: jobs lint, test (Postgres service
       container) and build (matrix: api, jobs); on every PR and push to `main`;
       pip caching (Docker layer caching only if builds turn out slow)
- [x] 3. First PR: push branch, `gh pr create`, `gh pr checks --watch`, merge;
       branch protection on `main` (CI must pass before merging)
- [x] 4. Security: Trivy image scan (fail on CRITICAL) + Dependabot updates for
       pip packages, base images and GitHub Actions
- [x] 5. Smoke test: CI starts the full stack with `docker compose up` and checks
       that a result for the target reaches `/status`

Not in Phase 2: pushing images to a registry (ECR + OIDC in Phase 3). Cost: €0.

Decisions (2026-12-07):
- Repo made **public**: enables branch protection on the free plan, unlimited
  Actions minutes. History checked first: no secrets, `.env` never committed.
  Commits now use the GitHub noreply email (personal email blocked on push).
- **Trunk-based** branching: short-lived feature branches → PR → `main`.
  Environments (Phase 7) will promote the same image, not merge between branches.
  (devopsscripts used long-lived dev/qa/main branches; simpler this way.)

### Step 1 — CI scripts, run locally first (2026-12-07)
Same convention as devopsscripts: each CI stage is a script in `scripts/`, so the
workflow YAML stays thin and every stage can be run locally exactly as CI runs it.
- `scripts/lint.sh`: ruff check + ruff format --check (Python), hadolint
  (Dockerfiles), shellcheck (scripts). Linters run as pinned Docker images:
  nothing to install.
- `scripts/unit-tests.sh`: both suites; requires `DATABASE_URL` (fails early if missing).
- `scripts/build-docker.sh`: builds both images tagged with the short git SHA
  (immutable: one tag = one exact code version) + OCI labels (revision, created,
  source). Optional `REGISTRY` prefix for Phase 3 (ECR).
- `ruff.toml`: one config for the repo. Rule sets E/W/F/I/B/UP/S (S = bandit security).
  `known-first-party = ["app"]` so imports of our own code are sorted correctly.
- Root `requirements-dev.txt` installs everything (api + jobs + ruff) in one go.
- Fixes found by the linters: modern `datetime.UTC`, import order, explicit
  `WORKDIR` in the builder stages (DL3045), and **numeric** `USER 10001`
  (DL3066; Kubernetes `runAsNonRoot` can only verify a numeric UID).

### Step 2 — CI workflow (2026-12-07)
- `.github/workflows/ci.yml`, triggered by every `pull_request` and by `push` to `main`.
  Three jobs in parallel, each on a fresh runner VM, each just calling a script:
  - **lint** → `scripts/lint.sh`
  - **test** → `scripts/unit-tests.sh`, with a Postgres 18 **service container**
    (GitHub waits for its `pg_isready` healthcheck; password is CI-only, not a secret)
  - **build** → `scripts/build-docker.sh`, as a **matrix** (`api`, `jobs`) tagged
    with the full commit SHA. `fail-fast: false` so one failure doesn't hide the other.
- `permissions: contents: read`: the run's `GITHUB_TOKEN` can only read code.
- `concurrency` + `cancel-in-progress`: a new push cancels the outdated run.
- `timeout-minutes` per job (default would be 6 hours).
- Actions pinned to **full commit SHAs** (tags can be moved; a SHA can't), with
  the version in a comment. Dependabot will bump them (step 4).
- pip cache via `setup-python`, keyed on all `requirements*.txt`.
- Docker layer cache deliberately left out: the GitHub cache backend needs
  extra plumbing that breaks "the script runs the same locally". Measure first.
- `lint.sh` now also runs **actionlint** on workflow files (verified: it catches
  a misspelled runner label and a misspelled matrix variable before pushing).
- `build-docker.sh` takes `COMPONENTS=api|jobs` so the matrix builds one image per job.

### Step 3 — First PR + branch protection (2026-12-07)
- PR #1 (`phase-2-ci`): all 4 checks green on the first run (~35 s, jobs in
  parallel); 7 + 12 tests ran against the Postgres service container.
- Ruleset `protect-main` (Settings → Rules → Rulesets) on the default branch:
  restrict deletions, block force pushes, require a PR (0 approvals: you can't
  approve your own PR), require the checks `Lint`, `Unit tests`,
  `Build image (api)`, `Build image (jobs)` from the GitHub Actions source. No bypass.
- Verified: a direct `git push` to `main` is rejected.
- Merged with `gh pr merge --squash --delete-branch`; CI ran again on `main` (push event).
- Check names = the jobs' `name:` (without the `CI/` prefix and `(pull_request)`
  suffix that `gh` displays). **Renaming a job means updating the ruleset**, or
  every PR waits forever for a check that never comes.
- From now on every change, docs included, goes through a branch + PR.

### Step 4 — Image scanning + Dependabot (2026-12-07)
- First Trivy scan: 0 CRITICAL, but 12 fixable HIGH per image. Root causes:
  - 5 were **pip's own vendored libraries** (urllib3, msgpack, setuptools inside
    `pip/_vendor`), from two copies of pip: the base image's and the venv's.
    Fix: venv created `--without-pip`, packages installed into it by the base
    image's pip (`pip --python /opt/venv/bin/python install ...`), and the base
    pip uninstalled in the runtime stage. No package installer ships anymore.
  - 7 were OS packages (OpenSSL, zstd) fixed in Debian but not yet in the
    `python:3.14-slim` image. Fix: `docker build --pull` always checks for a
    newer base image, so the fix arrives with Docker's next rebuild.
- `scripts/scan-docker.sh`: Trivy (pinned by version **and digest**: security
  tools are a supply-chain target) prints all HIGH/CRITICAL as a report, then
  **fails only on fixable CRITICAL** (`--ignore-unfixed`). An unfixed CVE isn't
  actionable; blocking on it would keep every PR red. Stricter later = add HIGH.
- Gate verified both ways: our images pass; an old `python:3.12.0-slim-bookworm`
  fails with 13 fixable CRITICAL (e.g. CVE-2023-45853 in zlib). An EOL Debian
  (buster) passes, because its CRITICALs will never get a fix: a reminder that
  "no fixable CVEs" isn't "safe", and EOL images must be replaced anyway.
- CI: scan runs inside the existing build job (the image only exists on that
  runner); the job keeps its name so the required checks still match.
- `.github/dependabot.yml`: weekly PRs for pip (grouped), Dockerfile base
  images, docker-compose images and GitHub Actions SHAs (grouped).
  Not covered: images pinned inside scripts (hadolint, shellcheck, actionlint,
  trivy) and the CI Postgres service image: update those by hand.
- Gotcha: the VM disk filled up (40 GB, 100%) mid-step; two file writes failed.
  12 GB were old snap revisions in /var/lib/snapd.
- Gotcha #2 (same as Phase 1 step 4): a `DATABASE_URL` exported in the shell for
  the tests overrode `.env`, and the api container exited trying `localhost`.
  Structural fix: `docker-compose.yml` now **builds** the containers' URL from
  `POSTGRES_USER/PASSWORD/DB` (`postgresql://${POSTGRES_USER}:...@postgres:5432/...`),
  and `DATABASE_URL` is gone from `.env`. A shell `DATABASE_URL` can no longer
  leak into the containers (verified with `docker compose config`), and it's
  free to mean "how tests on the VM reach Postgres".

### Step 4b — Dependabot rules (2026-12-07)
- The first Dependabot run opened 4 PRs within minutes, all green in CI and all
  wrong to merge: postgres 18→19 (major: can't read the old data files, CI can't
  see it because it starts with an empty DB), python 3.14→3.15 split into two PRs
  (api and jobs would drift apart; CI and ruff still on 3.14), nginx 1.30→1.31
  (mainline; we run stable). **Lesson: green CI only proves what the tests test.**
- `dependabot.yml` now ignores major postgres updates and minor+major python and
  nginx updates, and groups both Dockerfiles into one PR. Version migrations of
  databases and languages are planned by hand; patch/security updates still flow
  (and `--pull` picks up rebuilt `3.14-slim` images).
- Turned on Dependabot **alerts** + **security updates** (Settings → Advanced
  Security): immediate PRs for known CVEs, separate from the weekly version updates.
- Where to check Dependabot: Actions → "Dependabot Updates" (one run per
  ecosystem, with logs), or Insights → Dependency graph → Dependabot tab.

### Step 5 — Full-stack smoke test (2026-12-07)
- `scripts/smoke-test.sh` automates Phase 1's "Done when" list: `up --wait`
  (all healthchecks pass) → add a monitor through the dashboard's `/api` proxy
  → it turns UP → `stop target` → DOWN in `/status` + an ALERT in the worker logs.
- Isolated: own Compose project (`-p pingboard-smoke`) and
  `docker-compose.smoke.yml`, which removes all published ports with `!reset []`.
  Runs next to the normal stack on the same VM without port clashes or touching
  its data; `down --volumes` deletes only the smoke project's volume.
- Uses `--env-file .env.example` (committed defaults, no local `.env` needed) and
  `CHECK_INTERVAL_SECONDS=5` from the shell (Compose precedence, on purpose this time).
- Talks to the stack from inside: busybox `wget` in the dashboard container,
  so the nginx reverse proxy is tested too.
- Polls with a 90 s timeout instead of fixed sleeps. On failure it prints the
  container logs before cleanup (`trap ... EXIT`): in CI they're the only evidence.
  Verified both ways: passes in ~60 s locally; a broken expectation fails with
  a clear TIMEOUT line + logs, and leaves nothing behind.
- shellcheck caught a flaky-test bug before it ever ran in CI: `compose logs | grep -q`
  under `pipefail` can fail even when grep matches (grep exits early, the writer
  gets a broken pipe). Fixed with process substitution: `grep -q ... < <(cmd)`.
- CI: new `Smoke test` job, added to the ruleset's required checks.

### Phase 2 — done (2026-12-07)
Every PR now gets: lint (ruff, hadolint, shellcheck, actionlint), unit tests
against a real Postgres, both images built and scanned by Trivy, and a full-stack
smoke test. `main` only accepts green PRs. Dependabot proposes updates weekly
and security fixes immediately. Cost: €0.

## Phase 3 — Terraform: AWS foundations

Plan:
- [x] 0. Prerequisites (you, in the AWS console, €0): permissions for the
       Terraform user, region choice, check billing alerts reach your email
- [x] 1. `infra/bootstrap`: S3 state bucket (versioned, encrypted, no public
       access, S3-native locking), AWS Budget alarm, GitHub OIDC provider.
       Long-lived: the only stack not destroyed routinely. Terraform fmt/validate
       added to `scripts/lint.sh`. Cost: < €0.10/month
- [x] 2. `infra/dev` + network: VPC across 2 AZs, public + private subnets,
       default security group locked down (the others arrive with the steps
       that use them), **no NAT gateway**. First destroy → apply drill. Cost: €0
- [x] 3. ECR repos (api, jobs) + CI pushes images on merge to `main` via OIDC:
       an IAM role only this repo's `main` branch can assume, allowed to push to
       those 2 repos only. No AWS keys stored in GitHub. Cost: ~€0.03/month
- [x] 4. RDS Postgres in the private subnets (db.t4g.micro, single-AZ, password
       managed by RDS in Secrets Manager, no final snapshot, no deletion
       protection in dev). Cost: ~€0.02/hour while it exists → destroy after sessions
- [x] 5. Frontend: private S3 bucket + CloudFront (Origin Access Control), the
       dashboard uploaded. `/api` stays unwired until Phase 4. Cost: €0 (free tier)
- [x] 5b. Custom domain: the dashboard at `pingboard.sodeep.link` (existing
       Route 53 zone from devopsscripts). ACM certificate in **us-east-1**
       (CloudFront only takes certificates from there), validated by DNS records,
       plus an alias record → CloudFront. Cost: €0 (public ACM certs are free; the
       zone already costs $0.50/month). The zone itself is **read, never managed**
       by Terraform: destroying it would change its nameservers and break the domain
- [x] 6. Drill: `destroy` the whole dev stack, `apply` it back from nothing,
       twice, no manual steps. Time it.

Done when: `infra/dev` goes from nothing to running and back with one command
each, repeatably; CI pushes images to ECR with no stored keys; a budget alarm
emails you before costs surprise you.

Design rules:
- **Destroyable by design.** Everything deployable must survive repeated
  destroy/recreate (disaster recovery, upgrades, and €0 between sessions):
  `force_destroy`/`force_delete` on buckets and ECR, `skip_final_snapshot` on
  RDS in dev, nothing created by clicking. Only `infra/bootstrap` is long-lived,
  because it holds the state of everything else.
- **Stacks split by lifecycle**: bootstrap (rarely changes), shared (always on
  but destroyable: ECR + CI role, needed by every environment), dev (destroyed often).
- **Remote state in S3 with S3-native locking** (`use_lockfile`, Terraform 1.10+);
  no DynamoDB table (that locking method is deprecated).
- **No NAT gateway** (~€35/month just for existing). Private subnets get no
  internet access; AWS services are reached through VPC endpoints when needed.
- **OIDC, not access keys**, for CI → AWS.
- Reused from devopsscripts: `common_tags` (Project/Environment/ManagedBy),
  `${project}-${environment}-<thing>` names, saved-plan scripts
  (`plan -out` → `apply tfplan`), per-environment `.tfvars`.

### Step 0 — Prerequisites: permissions for the Terraform user (2026-12-08)
- Region: eu-west-1 (as in devopsscripts); CLI default set to it.
- `DevOpsAdmin` now has exactly: `PowerUserAccess` (everything except IAM /
  Organizations / account), `IAMReadOnlyAccess`, and `TerraformCaller-Pingboard`
  (IAM writes only for `pingboard-*` roles/policies + the GitHub OIDC provider),
  applied by hand as root. See `infra/bootstrap/iam/README.md`.
- **Permissions boundary**: a `pingboard-*` role can only be created with the
  boundary `PowerUserAccess`, a ceiling no attached policy can exceed. Closes the
  classic escalation (create a role with AdministratorAccess, assume it).
- Findings: the old `LambdaTerraformLearningDeploy` policy and an **inline**
  policy `RoleRelatedPermissions` (CreateRole + AttachRolePolicy on `*`) each let
  DevOpsAdmin become admin. Both removed, plus redundant EC2/VPC/ELB/Route 53
  policies. Lesson: permissions add up across attached, inline and group
  policies; an Allow anywhere wins unless explicitly denied. Audit all of it.
- `infra/bootstrap/iam/check-permissions.sh`: IAM policy simulator (read-only),
  10 escalation attempts must be denied, 7 Terraform needs allowed. All pass.
- Root: MFA on, no access keys. Billing access for IAM users activated.
- Gotcha: VS Code terminals inherited stale `AWS_ACCESS_KEY_ID`/`SECRET` env vars
  (InvalidClientTokenId); env vars beat `~/.aws/credentials`. `unset` fixed it.
- The AWS account ID landed in the public repo with PR #11 (it's in ARNs). Not a
  secret, history left as is; from now on it's never written to the repo
  (`${ACCOUNT_ID}` placeholder + envsubst, `aws_caller_identity` in Terraform).
- Domain: Route 53 zone `sodeep.link` (from devopsscripts) is live; added step 5b.

### Step 1 — Bootstrap stack: state bucket, budget, OIDC (2026-12-09)
- `infra/bootstrap` (9 resources, < €0.01/month): S3 bucket
  `pingboard-tfstate-<random>` (versioned, SSE-S3, public access blocked,
  HTTPS-only policy, old versions expire after 90 days, `prevent_destroy`),
  budget `pingboard-monthly` ($10, emails at 50% / 100% actual and 100%
  forecast), GitHub Actions OIDC provider (no thumbprint needed anymore).
- Bootstrap chicken-and-egg: first apply with local state, then `backend.tf`
  (bucket name written out: backend blocks can't use variables) +
  `terraform init -migrate-state`. S3-native locking (`use_lockfile`), no DynamoDB.
- Workflow from devopsscripts: `plan -out=tfplan`, review, `apply tfplan`.
- Provider `default_tags` replace devopsscripts' `common_tags` + `merge()`.
- Bucket name: random suffix (`random_id`) for global uniqueness, instead of the
  account ID. Email for the budget in gitignored `terraform.tfvars`.
- `scripts/lint.sh`: `terraform fmt -check` + `validate` (in Docker, on a copy,
  `-backend=false`) for every stack; shellcheck now covers every tracked `.sh`
  (it only did `scripts/*.sh`, so `check-permissions.sh` wasn't linted).
- Gotcha #3 of env-var precedence: VS Code's Python extension
  (`python.terminal.useEnvFile`) loaded `.env` into every terminal, including
  the dummy `AWS_ACCESS_KEY_ID=local` for ElasticMQ → Terraform got
  InvalidClientTokenId (and `AWS_DEFAULT_REGION` would have pointed the CLI at
  Frankfurt). Fix: those 4 fixed local values moved from `.env` into
  `docker-compose.yml`; `.env` holds no `AWS_*` anymore. Rule: nothing naming a
  cloud identity in files that tools load automatically.
- S3 lifecycle configuration took 56 s to apply: normal (eventual consistency;
  the provider waits until it can read the setting back).

### Step 2 — Network: `infra/dev` (2026-12-09)
- `infra/dev` (13 resources, €0): VPC `10.20.0.0/16`; in eu-west-1a/b a public
  (`10.20.0.0/24`, `10.20.1.0/24`) and a private (`10.20.10.0/24`,
  `10.20.11.0/24`) subnet, computed with `cidrsubnet()`; internet gateway; public
  route table (`0.0.0.0/0` → IGW) and private one (local VPC route only: that's
  what makes a subnet private); default security group adopted and emptied.
- No NAT gateway, no automatic public IPs (`map_public_ip_on_launch = false`).
- State: same bucket, key `dev/terraform.tfstate`. Destroying dev never touches
  the bucket or bootstrap's state.
- **First drill**: apply → destroy (13 destroyed in 13 s) → apply. New VPC ID,
  `plan` shows no changes afterwards. Terraform destroys in reverse dependency
  order (associations → subnets/route tables → IGW → VPC), in parallel where it can.
- Tip: VPC console → Your VPCs → Resource map draws the subnets and routes.

### Step 3 — ECR + CI image push via OIDC: `infra/shared` (2026-12-09)
- New stack `infra/shared` (state key `shared/terraform.tfstate`, 6 resources,
  ~€0.03/month): images must outlive `dev` (destroyed after every session) and
  will serve staging/prod later, so they get their own lifecycle.
- ECR repos `pingboard-api`, `pingboard-jobs` (one `for_each`):
  - **immutable tags**: a tag can never be overwritten, so `<sha>` always means
    the same bytes;
  - basic scan on push (AWS's, on top of Trivy in CI);
  - `force_delete = true` (destroyable even with images inside);
  - lifecycle policy: untagged images gone after 1 day, newest 20 kept.
- IAM role `pingboard-ci-ecr-push` (PowerUserAccess as boundary, 1 h sessions):
  - **trust policy** (who may assume it): GitHub's OIDC provider, `aud` =
    `sts.amazonaws.com`, `sub` = this repo's `main` branch, exact match;
  - **permissions** (what it may do): `ecr:GetAuthorizationToken` (account-wide
    by design) + push/read layer actions on the 2 repo ARNs only.
- CI build job: `id-token: write`; after build + scan, on push to `main` only,
  `configure-aws-credentials` (OIDC) → `scripts/publish-docker.sh` (tags with the
  full SHA, skips tags already in ECR so re-runs don't fail on immutability).
  Build once, push what was scanned. On PRs both steps show as skipped
  (`gh run view --job <id>` lists steps).
- Verified: ECR holds a tag from the VM (`0223cc9`) and the full SHAs of the
  two merge commits, pushed by CI with no stored AWS keys.

Lessons:
- **Role ARN as a secret, not a variable**: Actions logs of a public repo are
  public, and only secrets are masked. With `mask-aws-account-id: true` the push
  log shows `***.dkr.ecr...`.
- **Provenance attestation**: Docker 29 (containerd image store) attaches one by
  default, turning each image into an *index* + 2 untagged manifests. The
  "untagged after 1 day" rule could delete the real image under the tag.
  `docker build --provenance=false` → one plain manifest per tag.
- **GitHub's immutable OIDC subject**: newer repos send
  `repo:owner@<id>/repo@<id>:ref:...`, not `repo:owner/repo:ref:...`, so the
  first push failed with `Not authorized to perform sts:AssumeRoleWithWebIdentity`.
  The numeric IDs survive renames, so a re-registered name can't match the trust
  policy. Look it up: `gh api repos/OWNER/REPO/actions/oidc/customization/sub`.
  Debug rule: compare the token's `sub`/`aud` with the trust policy.
- **Snap aws CLI**: it has a private `/tmp`; `> /tmp/file` fails with "Bad file
  descriptor". Capture output in `$(...)` instead.

### Step 4 — RDS Postgres: `infra/dev/database.tf` (2026-12-09)
- 6 resources in the dev stack (~$0.017/hour for the instance + a few cents of
  storage/secret while it exists, €0 once destroyed):
  - **DB subnet group**: the 2 private subnets (RDS requires 2 AZs even for one
    instance).
  - **Security groups by reference**: `pingboard-dev-db` allows 5432 only from
    members of `pingboard-dev-db-clients` (the "badge"), no IP ranges. Phase 4's
    pods get the badge. The db group has no outbound rules: security groups are
    stateful, replies always pass.
  - **DB instance** `pingboard-dev-db`: Postgres 18 (major pinned, minors
    auto-applied), db.t4g.micro, 20 GB gp3, encrypted, `publicly_accessible =
    false`, single-AZ. TLS forced by the default parameter group.
  - **Password**: `manage_master_user_password` → RDS generates it, stores and
    rotates it in Secrets Manager (owned by RDS, deleted with the instance). Never
    in code, state or terminal.
- Destroyable in dev: no backups, `skip_final_snapshot`, no deletion protection,
  `apply_immediately`. Prod will flip these.
- Verified: `available`, not public, encrypted; the hostname resolves to a
  10.20.x private IP and port 5432 is unreachable from the VM. Then `destroy`:
  no VPC, security groups, RDS secret or snapshot left behind.
- First RDS in the account: AWS created the service-linked role
  `AWSServiceRoleForRDS` (used by RDS itself; stays, free).
- Not yet done: an actual connection. Without NAT, nothing in the private subnets
  can reach Secrets Manager or install `psql` yet; the first real connection
  comes from a pod in Phase 4.

### Step 5 — Dashboard on S3 + CloudFront: `infra/dev/frontend.tf` (2026-12-09)
- 9 resources (€0: CloudFront's free tier covers 1 TB + 10M requests/month):
  - **Private bucket** `pingboard-dev-dashboard-<random>`: encrypted, public
    access blocked, TLS-only, `force_destroy`.
  - **OAC (Origin Access Control)**: CloudFront signs its requests to S3; the
    bucket policy allows `s3:GetObject` to `cloudfront.amazonaws.com` only when
    `AWS:SourceArn` is our distribution (otherwise anyone's distribution could
    read it).
  - **Distribution**: HTTPS on `*.cloudfront.net` (HTTP → 301), `index.html` as
    root object, AWS-managed CachingOptimized + SecurityHeadersPolicy (HSTS,
    X-Frame-Options, ...), PriceClass_100 (EU + North America edges).
  - **Upload by Terraform** (`aws_s3_object`, re-uploaded when its MD5 changes),
    so `apply` alone recreates the site. `Cache-Control: max-age=60`: new
    versions are live within a minute, no invalidations. CI takes over in Phase 7.
- `scripts/lint.sh`: `terraform validate` now sees the whole repo read-only
  (stacks may read files outside `infra/`), without copying `.terraform/`.
- Verified: CloudFront `200` with security headers, `x-cache` Miss → Hit; the
  bucket URL directly → `403`; the page loads in the browser and shows "Can't
  reach the API: API answered 403".
- Why 403 and not 404 for `/api/status`: CloudFront has `s3:GetObject` but not
  `s3:ListBucket`, so S3 won't reveal whether a missing file exists. Phase 4 adds
  a CloudFront `/api/*` route to the API.

### Step 5b — Custom domain: https://pingboard.sodeep.link (`infra/dev/domain.tf`, 2026-12-09)
- 5 resources + 2 in-place changes, €0 extra (public ACM certificates are free,
  alias queries to CloudFront are free; the zone already existed):
  - **Zone read, never managed**: `data "aws_route53_zone"`. Destroying it
    would change its nameservers and break the domain.
  - **ACM certificate in us-east-1** (CloudFront only takes certificates from
    there): a second provider configuration, `provider "aws" { alias =
    "us_east_1" }`, used only where a resource says `provider = aws.us_east_1`.
  - **DNS validation**: ACM asks for a CNAME proving we control the domain;
    Terraform creates it, and `aws_acm_certificate_validation` (no AWS object)
    waits until the certificate is ISSUED. The record stays for auto-renewals.
  - **Distribution**: `aliases = [pingboard.sodeep.link]`, our certificate,
    `sni-only` (free; dedicated IPs would be $600/month), minimum TLS
    `TLSv1.2_2021` (was `TLSv1`).
  - **Alias records** `A` + `AAAA` → CloudFront (like a CNAME, but answered by
    Route 53 itself, free, follows CloudFront's IPs).
- Hostname is a variable (`dashboard_domain`): staging/prod get their own in Phase 7.
- Verified: `dig` returns CloudFront IPv4 + IPv6 addresses; HTTPS 200; HTTP → 301;
  certificate `CN=pingboard.sodeep.link`, issuer Amazon, valid until 2027-06;
  `plan` shows no changes after apply.
- Cache states seen: `Miss` (fetched from S3), `Hit` (served from the edge),
  `RefreshHit` (copy older than max-age=60, S3 said "unchanged" → reused).

### Step 6 — Drill: destroy → apply → check, twice (2026-12-09)
- New `scripts/check-dev.sh` (read-only, ~20 s): 9 checks of everything verified
  by hand in steps 2–5b: `plan` shows no changes; RDS available / not public /
  encrypted; 5432 unreachable from outside; CloudFront 200; bucket direct 403;
  DNS record, HTTPS 200, HTTP 301 and certificate CN on the custom domain.
- Drill commands (saved plans, so no `yes` prompt distorts the timings):
  `time (terraform plan -destroy -out=tfplan && terraform apply tfplan)`, then the
  same without `-destroy`, then `check-dev.sh`.
- Both rounds: 9/9 checks passed after each rebuild, no manual steps. Then a
  final destroy; afterwards nothing left (state empty; no VPC, RDS, RDS secret,
  distribution, certificate or bucket; the zone back to NS + SOA only).
- Timings (32 resources each way):

  | | Round 1 | Round 2 | Final |
  |---|---|---|---|
  | Destroy | 4 min 35 s | 5 min 02 s | 6 min 07 s |
  | Apply | 5 min 10 s | 5 min 10 s | – |
  | Checks | 9/9 | 9/9 | – |

  The slow parts: RDS (~1 min 51 s to delete, ~4 min 57 s to create) and
  CloudFront (3.5–4.5 min to delete: disable, wait for every edge, delete;
  ~2 min 55 s to create). Each Route 53 change ~30–47 s (Terraform waits until
  all AWS nameservers have it). Destroy time varies with CloudFront; apply is
  steady because RDS is the critical path.

  Everything else takes seconds; Terraform runs independent resources in
  parallel and orders the rest by their references (the certificate waits for
  its DNS record, CloudFront for the certificate, the alias records for CloudFront).
- New each round: VPC/subnet/SG IDs, bucket suffix, distribution, certificate.
  Same each round: names, the DNS validation record (deterministic per domain +
  account), and the domain.
- **DNS negative caching**: after the rebuild the browser said "site can't be
  reached" while `check-dev.sh` passed. The local resolver had cached NXDOMAIN
  (looked up during the gap) for up to 15 min: the zone's SOA sets negative
  caching to min(SOA TTL 900 s, minimum field 86400 s). Authoritative servers and
  1.1.1.1/8.8.8.8 already answered. Fix: `resolvectl flush-caches` (+ the
  browser's own DNS cache) or wait. Lesson for prod (Phase 7): don't destroy a
  live domain's records routinely; keep the public name in a stack that isn't.

## Phase 3 — Review
- Stacks by lifecycle: `bootstrap` (permanent: state bucket, budget, OIDC
  provider), `shared` (always on: ECR, CI push role), `dev` (32 resources,
  ~5 min up / ~5–6 min down, ~$0.02/hour while up, €0 when down).
- IAM: Terraform user limited by TerraformCaller-Pingboard + permissions
  boundary; CI uses OIDC (no keys) with a role only `main` can assume and that
  can only push to 2 repos.
- Network least privilege: private subnets without NAT, database reachable only
  from the `db-clients` security group, bucket readable only by our distribution.
- Carried into Phase 4: the API on EKS, a CloudFront `/api/*` route to it, and
  the first real database connection (pods get the `db-clients` group).

## Phase 4 — Kubernetes: kind locally, then EKS

Plan:
Part A — kind on the VM (€0):
- [x] 0. Tools: `kubectl`, `kind`, `helm` (pinned versions). First cluster;
       explore nodes, namespaces, system pods.
- [x] 1. Data services as Kubernetes objects: Postgres as a StatefulSet with a
       PersistentVolumeClaim, ElasticMQ, a Service each, settings in a ConfigMap
       and Secret. Plain YAML, one object at a time.
- [x] 2. The app: Deployments for api, worker (×3), checker, dashboard, target;
       images loaded into kind; liveness/readiness probes, resource requests/limits,
       non-root security context. Done when the Phase 1 test passes inside
       Kubernetes (add URL → results; target scaled to 0 → ALERT), and a killed pod
       is replaced.
- [x] 3. Helm chart `charts/pingboard` + `values-kind.yaml`; `helm upgrade
       --install` / `helm rollback`. Lint: `helm lint` + kubeconform. CI: kind smoke test.
  - [x] 3a. The chart replaces the plain manifests; `kind-deploy.sh` uses Helm
  - [x] 3b. `helm lint` + kubeconform in `scripts/lint.sh`
  - [x] 3c. CI job: kind cluster + chart + the Phase 1 test

Part B — EKS (paid: ~$0.25/hour while up, destroyed after every session):
- [x] 4. EKS cluster in `infra/dev`: control plane, managed node group
       (2 × t3.medium, **public subnets, no inbound from the internet**), add-ons,
       access entries for `kubectl`. Cluster + node IAM roles, each policy explained.
- [x] 5. App on EKS with `values-eks.yaml`: images from ECR, RDS with its
       password synced from Secrets Manager by External Secrets Operator, real SQS
       queue (+ dead-letter queue) from Terraform. AWS access via EKS Pod Identity,
       one least-privilege role per component. First real database connection.
  - [x] 5a. Terraform: SQS queue + DLQ, Pod Identity roles (checker, worker,
        ESO, vpc-cni), database reachable from the cluster
  - [x] 5b. Chart: ServiceAccounts, `values-eks.yaml`, ExternalSecret for the
        database URL; lint the EKS variant too
  - [x] 5c. `scripts/eks-deploy.sh` (ESO + chart); paid session: apply, deploy,
        test end to end, destroy
- [x] 6. Public entry: ALB created by Terraform, filled with the api pods by the
       AWS Load Balancer Controller (TargetGroupBinding); CloudFront `/api/*` →
       ALB. The dashboard at pingboard.sodeep.link works end to end.
       (Changed from "Ingress → ALB", see design rules.)
- [x] 7. Autoscaling: KEDA scales workers on SQS queue depth (1 → 5); flood the
       queue and watch.
  - [x] 7a. KEDA + ScaledObject in the chart, flood tool; tested on kind (ElasticMQ)
  - [x] 7b. KEDA's Pod Identity role (read queue depth only), KEDA in
        `eks-deploy.sh`; paid session: flood real SQS, plus the checks left over
        from step 6
- [x] 8. Drill: destroy → apply the whole dev stack incl. EKS + one deploy script;
       `check-dev.sh` extended. Time it.
       → `scripts/dev-up.sh` (plan → asks → apply → `eks-deploy.sh` →
       `check-dev.sh`, each stage timed) and `scripts/dev-down.sh` (plan -destroy
       → asks → destroy → kube context removed → leftover check). `check-dev.sh`
       gains EKS checks and an end-to-end one (add a monitor through the public
       API, wait for its first result, delete it). Two rounds, like Phase 3.

Out of scope: Lambda checkers (Phase 5; the checker stays a pod until then),
node autoscaling (Karpenter), service mesh, automatic deploys (Phase 7).

Done when: the same chart runs on kind and EKS; on EKS the dashboard works end
to end on the custom domain with RDS + SQS, workers autoscale on queue depth,
and the whole thing goes up and down with one command each.

Design rules / decisions:
- **Terraform builds AWS, Helm installs into the cluster.** No Terraform Helm
  provider (avoids a provider chicken-and-egg between cluster and its contents).
- **One chart, two values files** (kind, EKS): the same manifests everywhere.
- **Terraform owns the ALB** (decided at step 6; the plan was an Ingress, where
  the controller creates the ALB from inside the cluster). With an Ingress,
  CloudFront would need a second apply to learn the ALB's address, and an ALB
  Terraform doesn't know blocks deleting the VPC unless a teardown script removes
  it first. With a TargetGroupBinding the controller only registers pod IPs,
  needs far fewer permissions, and `terraform destroy` stays the whole teardown.
- **Nodes in public subnets (option A)** for dev: no inbound rules, outbound
  internet for the checker and public images, no NAT ($0.048/hour + $0.048/GB).
  Private nodes behind NAT (option B) is the production pattern: revisit for
  staging/prod in Phase 7 (one variable: which subnets the node group uses).
- **Budget raised to $25/month** (alerts at $12.50 actual, $25 actual/forecast):
  EKS sessions are ~$0.25/hour, but a forgotten cluster costs ~$180/month.

### Step 0 — Tools + first kind cluster (2026-12-10)
- `scripts/install-k8s-tools.sh`: kubectl v1.37.4, kind v0.33.0, helm v4.3.3 into
  `~/.local/bin` (no sudo), each checked against its published SHA-256.
- `k8s/kind-cluster.yaml`: 1 control plane + 2 workers, Kubernetes 1.37 (same
  as EKS's default), node image pinned by digest.
- Explored: nodes are Docker containers (172.19.0.x on Docker's "kind" network),
  pods get 10.244.x.x from the pod network (CNI: kindnet; on EKS the VPC CNI
  gives pods real VPC IPs). Three origins of pods, visible in their names: static
  pods (control plane, `-<node>` suffix), DaemonSets (one per node: kube-proxy,
  kindnet), Deployment → ReplicaSet → pods (coredns-<template hash>-<random>).
- Self-healing: deleted both coredns pods, new ones appeared (desired 2, actual 0).
- Drill: `kind delete cluster` 1 s, `kind create cluster` 23 s.

### Step 1 — Postgres + ElasticMQ as Kubernetes objects (2026-12-10)
- Plain YAML in `k8s/manifests/`, one object at a time (replaced by the Helm
  chart in step 3; git history keeps them).
- Namespace `pingboard`: one "folder" for everything; deleting it removes it all.
- Postgres as a **StatefulSet**: stable pod name (`postgres-0`) and its own disk
  through a `volumeClaimTemplate` → PVC `data-postgres-0` (kind's StorageClass
  `standard` = a folder in the node container; EBS on EKS). Verified: data
  survived deleting the pod. Headless Service (`clusterIP: None`) = DNS name
  `postgres` resolves straight to the pod.
- ElasticMQ as a Deployment (strategy `Recreate`: two in-memory queues must
  never run side by side) + Service `queue`. Its config is a ConfigMap generated
  from the same `queue/elasticmq.conf` Compose uses, mounted with `subPath`.
- Credentials: Secret `postgres` created from `.env` by command
  (`--dry-run=client -o yaml | kubectl apply -f -` = create or update), never in git.
- Probes: readiness ("send traffic?", replaces Compose's `depends_on`) and
  liveness ("stuck? restart it"). Requests (reserved, used for scheduling) and
  memory limits (above = OOMKilled). Non-root `securityContext` everywhere.
- Gotcha: `kubectl get -w` watches one resource type only (`pods,svc -w` fails).

### Step 2 — The app on kind (2026-12-11)
- Deployments: api, checker (×1), worker (×3), dashboard (nginx ×2), target;
  a Service for each one that serves HTTP. Same names as in Compose, so URLs
  like `http://api:8000` and `http://queue:9324` work unchanged.
- Settings: ConfigMap `pingboard-config` + `aws-local` (ElasticMQ endpoint and
  dummy keys; kind only, Pod Identity replaces it on EKS). Each pod gets only
  what it needs: the checker has no database credentials, the worker takes a
  single key with `configMapKeyRef`.
- `DATABASE_URL` built by Kubernetes from the Secret: `$(POSTGRES_USER)` expansion.
- Hardening: `runAsNonRoot`, `readOnlyRootFilesystem` (nginx gets an `emptyDir`
  for `/tmp`), all capabilities dropped. Worker: `terminationGracePeriodSeconds: 15`.
- Images: `kind load docker-image` copies them into the nodes;
  `imagePullPolicy: Never` fails loudly instead of searching Docker Hub.
- `scripts/kind-deploy.sh`: Secret + ConfigMaps from files, build, load, apply, wait.
  Weakness: fixed tag `kind` = no change seen = needed `rollout restart` (fixed in step 3).
- No `depends_on` in Kubernetes: everything starts at once; the checker's first
  round got "Connection refused" from the API and simply retried. Apps must
  tolerate dependencies being briefly unavailable.
- Verified (Phase 1 test inside Kubernetes): URL added in the dashboard
  (`kubectl port-forward svc/dashboard 8082:8080`) → UP; `scale deployment target
  --replicas=0` → DOWN + one ALERT; deleted workers replaced in seconds; the
  cluster came back by itself after a VM reboot.
- Gotchas: a typo in a label selector (`app.kubernets.io/...`) isn't an error, it
  just matches nothing (with `-w`, silently). `kubectl get pods --show-labels` helps.

### Step 3a — Helm chart (2026-12-11)
- `charts/pingboard`: the step 1-2 manifests as **templates** (`{{ ... }}` filled
  in from values). `values.yaml` = defaults (AWS-shaped: external DB and queue,
  kind-only parts off); `values-kind.yaml` switches on postgres, elasticmq,
  aws-local, dashboard, target and sets `pullPolicy: Never`. Order of priority:
  `values.yaml` < `-f values-kind.yaml` < `--set`.
- One **release** (`pingboard`) per namespace; Helm stores each revision, so
  `helm history` / `helm rollback <rev>` work. A rollback is a new revision.
- `_helpers.tpl`: shared snippets (labels, image name, hardening, DATABASE_URL).
  Recommended labels `app.kubernetes.io/*`; selectors use only labels that
  never change (selectors are immutable).
- Image tag = git SHA (`-dirty-<time>` suffix for uncommitted changes): new
  code = new tag = Kubernetes rolls out by itself. No more `rollout restart`.
- `checksum/config` annotations: a hash of a ConfigMap in the pod template, so
  a settings/file change also rolls out new pods (env vars are read at start,
  and `subPath` mounts never see ConfigMap updates).
- Files (dashboard page, nginx.conf, elasticmq.conf, target page) passed with
  `--set-file`: still one source of truth with Compose.
- Not in the chart: the namespace and the Secret (created by the script). The
  chart never holds secrets: values end up in Helm's release history.
- `helm uninstall` keeps the Postgres PVC (data safety); deleting the namespace removes it.
- `required` makes a missing image tag / queue URL a clear error. Image values
  are `quote`d (an empty tag rendered `pingboard-api:` = broken YAML).
- Verified in a throwaway namespace (`NAMESPACE=pingboard-test`): install 41 s,
  all pods ready first time, URL → UP, target to 0 → ALERT; upgrade
  (`worker.replicas=2`) → rollback to 1 → 3 workers again.
- Migrating the existing namespace: Helm won't adopt objects it didn't create,
  and selectors gained a label: `kubectl delete namespace pingboard` first.

### Step 3b — Chart linting (2026-12-11)
- `scripts/lint.sh` now checks the chart, in Docker like the other linters
  (`alpine/helm:4.3.3`, `ghcr.io/yannh/kubeconform:v0.8.0`), twice: with the
  kind values and with the AWS-shaped defaults, so both sides of every `if` are checked.
- `helm lint --strict`: chart structure and template errors (bad `{{ }}`,
  missing `required` values, output that isn't YAML).
- **kubeconform**: renders the chart (`helm template`, no cluster needed) and
  validates each object against the official schemas of Kubernetes 1.37.
  `-strict` = unknown fields are errors. Schemas are fetched from GitHub per run.
- Verified with three planted mistakes (`imagePullPolice`,
  `terminationGracePeriodSecond`, `replicas: "1"` as a string): `helm lint`
  passed all three, kubeconform caught all three. Without it, Kubernetes would
  have rejected them only at deploy time, or (older clients) silently dropped
  the misspelled field.

### Step 3c — Kubernetes smoke test in CI (2026-12-11)
- `scripts/kind-smoke-test.sh`: the Compose smoke test's checks, on Kubernetes.
  Deploys the chart into its own namespace `pingboard-smoke` (your `pingboard`
  namespace is untouched), with credentials from `.env.example` and checks every
  5 s (`--set config.checkIntervalSeconds=5`). Adds a monitor through the
  dashboard's `/api` proxy (`kubectl exec` + wget) → UP; target scaled to 0 →
  DOWN + ALERT in the workers' logs. Deletes the namespace at the end; on
  failure first prints pods, recent events and logs (the only evidence in CI).
- `kind-deploy.sh` gained `ENV_FILE` (default `.env`) and passes extra
  arguments through to `helm` (later `--set` wins).
- CI job **Smoke test (kind)**: installs the tools with our own pinned,
  checksummed installer, creates the same 3-node cluster from
  `k8s/kind-cluster.yaml`, runs the script.
- Gotcha avoided: `kubectl logs -l <selector>` shows only the last 10 lines per
  pod by default; `--tail=-1` = all of them.
- Locally: passed in 1 min 28 s. The api pod restarted once at startup (Postgres
  not ready yet) and recovered by itself: no `depends_on` in Kubernetes.

### Step 4 — EKS cluster: `infra/dev/eks.tf` (2026-12-13)
- 14 new resources (dev stack now 46): cluster `pingboard-dev` (Kubernetes 1.37,
  same as kind), managed node group 2 × t3.medium in the public subnets, 4
  managed add-ons, 2 IAM roles, an access entry. Plain `aws_eks_*` resources,
  no community module: every piece is visible.
- **Control plane role** `pingboard-dev-eks-cluster`: trusted by
  `eks.amazonaws.com` only; `AmazonEKSClusterPolicy` (network interfaces and
  security groups in our VPC, describe EC2/ELB).
- **Node role** `pingboard-dev-eks-node`: trusted by `ec2.amazonaws.com`;
  `AmazonEKSWorkerNodePolicy` (join the cluster), `AmazonEC2ContainerRegistryPullOnly`
  (pull only), `AmazonEKS_CNI_Policy` (attach pod IPs; really belongs to the
  vpc-cni pods via Pod Identity: **to revisit in step 5**). Node permissions,
  not the app's: pods get their own roles in step 5.
- Both roles carry the PowerUserAccess boundary (required by TerraformCaller-Pingboard).
  All EKS actions checked beforehand with the IAM policy simulator.
- Add-on order: vpc-cni, kube-proxy, eks-pod-identity-agent **before** the
  nodes (a node is Ready only once networking runs), coredns **after** (it
  needs nodes to run on). Versions: the default for 1.37, looked up by a data source.
- Access: `authentication_mode = "API"` (access entries, not the old
  `aws-auth` ConfigMap), no hidden admin for the creator; an explicit access
  entry gives the Terraform caller `AmazonEKSClusterAdminPolicy`.
- API endpoint: private (nodes) + public (kubectl, still needs AWS credentials
  and an access entry).
- `upgrade_policy = STANDARD`: at the end of standard support EKS upgrades the
  cluster instead of switching to extended support ($0.60/hour instead of $0.10).
- Public subnets now `map_public_ip_on_launch = true`: without a NAT gateway a
  public IP is the nodes' only way out. Verified inbound is closed: the node
  security group's only inbound rule is "from itself".
- Seen on the cluster: no control plane pods (AWS runs it); pods get real VPC
  IPs (coredns 10.20.0.184) from vpc-cni; max 17 pods per t3.medium (IP limit).
- Cost ~$0.21/hour for EKS (+ ~$0.02 rest of dev). Apply 11 min 12 s
  (46 resources), destroy 6 min 49 s; nothing left behind (checked ENIs, IPs,
  volumes, log groups).
- Gotcha: the snap `aws` CLI silently did nothing for `update-kubeconfig` run
  straight in the terminal (same quirk as Phase 3); run captured:
  `out=$($(terraform output -raw eks_kubeconfig_command)); echo "$out"`.
- `update-kubeconfig` switches the current kubectl context to EKS:
  `kubectl config current-context` before running plain kubectl commands.

### Step 5a — AWS pieces for the app (2026-12-13; applied and tested in 5c)
- `queue.tf`: SQS `pingboard-dev-check-results` + DLQ, same settings as
  `elasticmq.conf` (visibility 30 s, 5 receives → DLQ). Encrypted with an
  SQS-owned key (free). The DLQ accepts failures only from that queue.
- `pod-identity.tf`: **EKS Pod Identity**, one role per component, linked to
  (namespace, service account) by an association:
  - `checker`: `sqs:SendMessage` on the results queue, nothing else
  - `worker`: `sqs:ReceiveMessage` + `sqs:DeleteMessage` on it
  - `eso` (External Secrets Operator): read the one RDS password secret
  - `vpc-cni`: `AmazonEKS_CNI_Policy`, **moved off the node role** (step 4's
    simplification fixed: only the aws-node pods have it now)
  - the api gets no role: it never calls AWS
  - Trust policies check the session tags EKS sets (`eks-cluster-arn`,
    `kubernetes-namespace`, `kubernetes-service-account`): a role can only be
    used by its own service account in our cluster, even if misassociated.
- `database.tf`: Postgres allowed from the EKS cluster security group.
  "Security groups for pods" (badge per pod) needs trunk network interfaces,
  which t3 instances don't have, so the nodes as a whole are the clients.
- New permissions checked with the IAM policy simulator first (PutRolePolicy
  under the boundary, CreatePodIdentityAssociation, CreateQueue).
- Plan: 60 resources (46 + 14). Not applied alone: 5c applies and tests it all
  in one paid session.

### Step 5b — Chart ready for EKS (2026-12-13)
- `values-eks.yaml`: no Postgres, ElasticMQ, dashboard or aws-local; images
  from ECR (`IfNotPresent`); the target stays (to test alerts). Everything
  account-specific (registry, queue URL, DB host, secret ARN) is passed at
  deploy time from Terraform outputs, never committed.
- **ServiceAccounts** `api`, `checker`, `worker`: the names the Pod Identity
  associations match on. `automountServiceAccountToken: false`: our apps never
  call the Kubernetes API, so no token in the pods (Pod Identity uses its own).
- `AWS_DEFAULT_REGION` in the ConfigMap: Pod Identity gives credentials, not a
  region. kind keeps eu-central-1 (ElasticMQ's region).
- **External Secrets** (`externalsecret.yaml`, EKS only): a `SecretStore`
  (Secrets Manager, no credentials of its own: ESO's Pod Identity role) and an
  `ExternalSecret` that writes Secret `postgres` with one key, `DATABASE_URL`,
  built by ESO's template from the RDS secret's username + password.
  `database.urlFromSecret: true`: api and worker take just that key.
- RDS-generated passwords can contain `# ? % :` which break a URL: the
  template percent-encodes the password (`urlquery`). Tested before paying for
  anything: ESO on kind with its fake provider and the password
  `p#a?ss%w:rd&x/y` → `p%23a%3Fss%25w%3Ard%26x%2Fy`, and psycopg decodes it back exactly.
- Helm and ESO both use `{{ }}` templates: Helm must print ESO's literally,
  `{{ "{{" }} .username {{ "}}" }}`. A bare `{{ }}`, even in a comment, is a parse error.
- **Gotcha (finalizers)**: uninstalling ESO while an ExternalSecret still
  existed left the ExternalSecret, its CRD and two namespaces stuck in
  "Terminating" forever: its finalizer can only be removed by the ESO
  controller, which was gone. Fixed by removing the finalizer by hand
  (`kubectl patch ... -p '{"metadata":{"finalizers":null}}'`). **Teardown
  order on EKS: the app first, then ESO.**
- Lint: third variant `eks`; kubeconform validates ExternalSecret/SecretStore
  with schemas from the community CRDs-catalog. kind smoke test still passes.
  Chart version 0.2.0.

### Step 5c — The app on EKS (2026-12-13)
- `scripts/eks-deploy.sh`: reads the Terraform outputs and the account ID at
  deploy time (nothing account-specific in the repo), checks that ECR has the
  images for the commit (EKS runs what CI built and scanned; it never builds),
  kubeconfig (captured: snap quirk), installs **External Secrets Operator**
  (chart 2.15.0, pinned), then `helm upgrade --install` with `values-eks.yaml`.
- Session: apply 14 min 18 s (60 resources), deploy ~1 min, destroy 6 min 52 s,
  nothing left behind (incl. the RDS secret and both queues). Cost ≈ $0.25.
- Everything worked the first time:
  - vpc-cni with its own Pod Identity role: 0 restarts (the chicken-and-egg
    risk from 5a didn't happen); credentials variables injected into aws-node.
  - ExternalSecret `SecretSynced`: ESO read the RDS password via its role;
    Secret `postgres` holds one key, `DATABASE_URL`.
  - api connected to **RDS** at once (0 restarts), created the tables.
  - Monitor `http://target:8080/` → UP after ~40 s through **real SQS** → RDS;
    target scaled to 0 → one ALERT; back to 1 → RECOVERED.
- **Least privilege verified from inside the pods** (boto3 probes):
  - checker (role `pingboard-dev-checker`): receive, purge, read secrets,
    list S3 buckets → all AccessDenied
  - worker (role `pingboard-dev-worker`): send, purge, read secrets → all AccessDenied
  - api: no AWS credentials at all, no Kubernetes API token mounted
- Not yet: the public entry (the page at pingboard.sodeep.link still can't
  reach the API) → step 6.

### Step 6 — Public entry: CloudFront `/api/*` → ALB → api pods (2026-12-14)
- `infra/dev/alb.tf`: an **ALB owned by Terraform** in the public subnets. Its
  security group accepts port 80 **only from CloudFront** (the AWS-managed
  prefix list `com.amazonaws.global.cloudfront.origin-facing`) and sends only to
  port 8000 on the cluster. Target group of type `ip` (traffic goes straight to
  pod IPs), health check `/health`.
- `infra/dev/frontend.tf`: CloudFront gets a second origin (the ALB) for
  `/api/*`: caching disabled (status must be live), all methods, all viewer
  headers except Host. A 4-line **CloudFront Function** strips the `/api`
  prefix (`/api/status` → `/status`), so the page calls its own hostname: no
  CORS, the same page works locally behind nginx and in AWS.
- CloudFront → ALB is plain HTTP (viewers only ever see HTTPS). Production would
  put a certificate on the ALB under its own name → Phase 7.
- **AWS Load Balancer Controller** (chart 3.7.1, pinned, installed by
  `eks-deploy.sh`) used only for a **TargetGroupBinding** (new chart template):
  it keeps the target group filled with the IPs of the pods behind the `api`
  Service as they restart or scale. Its role `pingboard-dev-aws-lbc` is a custom
  least-privilege policy: read-only Describe calls + register/deregister targets
  in **our one target group**. (The official policy can create and delete any
  load balancer and change security groups.)
- Session: apply + deploy, then **the dashboard at https://pingboard.sodeep.link
  worked end to end**: 3 monitors added from the browser, checked through SQS,
  stored in RDS. Apply 11 min 24 s (71 resources), deploy ~1.5 min, destroy
  6 min 44 s; nothing left behind (no load balancer, target group, security
  group or ENI either). Cost ≈ $0.30.
- Not checked this session (moved to the start of the step 7 session): the
  controller logs for `AccessDenied` (a Describe call missing from the narrow
  policy wouldn't stop registration), target health in the ALB, the ALB refusing
  direct access (only CloudFront may reach it), the outage test from the browser.

### Step 7a — Workers autoscale on queue depth, on kind (2026-12-14)
- **KEDA** (Kubernetes Event-Driven Autoscaling, chart 2.21.1, pinned) installed
  by `kind-deploy.sh` into its own namespace, once per cluster. Kubernetes' own
  autoscaler (HPA) only knows CPU/memory out of the box; KEDA adds "external
  metrics" like an SQS queue's depth, then lets a normal HPA do the scaling.
- Chart: `worker-autoscaling.yaml` (when `worker.autoscaling.enabled`, on in
  both kind and EKS values):
  - **ScaledObject**: workers = messages (waiting + in flight) / 100, between
    1 and 5. Scale-down waits until the queue has been short for 60 s
    (Kubernetes' default is 5 minutes; short here so a test shows it).
  - **TriggerAuthentication**: how KEDA itself reads the queue depth. The
    workers don't: KEDA's operator does. kind: dummy keys from a Secret; EKS:
    KEDA's own Pod Identity role (7b).
  - The worker Deployment leaves `replicas` out when autoscaling is on;
    otherwise every `helm upgrade` would reset KEDA's choice.
- `scripts/flood-queue.sh`: runs `flood_queue.py` **inside the checker pod**
  (`kubectl exec -i ... python -`), reusing its queue settings and, on EKS, its
  IAM role (the only one allowed to send). Fake results are "up" and dated a
  year ago: real rows to save, but no status change and no ALERT.
- Test on kind: 20,000 messages sent in 4 s → HPA wanted 5 workers within
  10 s, 5 running after ~30 s, queue empty after ~70 s, back to 1 worker 60 s
  later. 20,000 rows in Postgres, 0 ALERTs. The kind smoke test (also in CI)
  now installs KEDA too, and still passes (2 min 9 s).
- Learned on the way:
  - KEDA warned that `pollingInterval` does nothing here: with at least 1
    replica the HPA asks KEDA for the metric itself, every 15 s.
    `pollingInterval` only matters when scaling from/to 0. Removed.
  - KEDA's pods restart once on first install: they generate their own TLS
    certificates, then restart to load them (by design).
  - KEDA 2.21 is tested on Kubernetes 1.34–1.36, not yet 1.37. It only uses
    stable APIs (HPA `autoscaling/v2`, external metrics) and works on our 1.37
    kind cluster; CI keeps checking that on every PR.

### Step 7b — Autoscaling on EKS, with real SQS (2026-12-14)
- `infra/dev/pod-identity.tf`: a sixth Pod Identity role, `pingboard-dev-keda`
  for `keda/keda-operator`: **`sqs:GetQueueAttributes` on the results queue,
  nothing else** (it sees how many messages wait, never a message itself).
- `scripts/eks-deploy.sh` installs KEDA 2.21.1 (same pin as kind) before the app.
- KEDA's docs only describe IRSA for AWS. Its source (2.21.1) settled it: with
  `podIdentity.provider: aws` and no role ARN, KEDA uses the AWS SDK's default
  credential chain, which includes EKS Pod Identity. Worked the first time.
- Session: apply 16 min 9 s (74 resources), destroy ~7 min (not timed), nothing
  left behind (incl. the new role). Cost ≈ $0.35.
- Results:
  - The HPA read the real queue depth at once (`0/100`); KEDA's operator got
    Pod Identity credentials. One burst of errors at startup, self-healed: KEDA
    reads the worker's environment, which refers to the `postgres` Secret, and
    ESO created that Secret in the same second.
  - KEDA's role, IAM policy simulator: `GetQueueAttributes` allowed; receive,
    send, delete, purge, list queues, read secrets → all denied.
  - **Flood, twice** (the second by accident, which was a free re-test):
    20,000 messages each → 5 workers, queue empty, back to 1 worker after the
    60 s wait. Exactly **40,000 rows** in RDS, dead-letter queue empty, 0 worker
    errors. 5 workers on SQS + RDS: roughly 300 messages/second.
- Checks left over from step 6, all passed:
  - Load Balancer Controller logs: 0 AccessDenied, api pod registered. The
    narrow custom policy is complete.
  - ALB target: `healthy`.
  - The ALB's own address from the internet: **times out** (only CloudFront's
    IP ranges may connect); the same API through CloudFront works.
  - Target scaled to 0 → ALERT after 57 s, shown red on the public dashboard.

### Step 8 — Drill: the whole EKS stack up and down, one command each (2026-12-14)
- `scripts/dev-up.sh`: clock check → `terraform plan` (saved) → **asks** (with
  the hourly cost) → apply → `eks-deploy.sh` → `check-dev.sh`; prints a timed
  summary. `scripts/dev-down.sh`: clock check → `plan -destroy` → asks →
  destroy → removes the kubectl context → **leftover check** (Terraform state
  empty; 0 EKS clusters, load balancers, EBS volumes, Pingboard VPCs, RDS
  instances: the things a controller in the cluster could create behind
  Terraform's back).
- `check-dev.sh` grew from 9 to ~23 checks: nodes, every pod ready in 4
  namespaces, ExternalSecret synced, TargetGroupBinding, ScaledObject, HPA
  reading the queue (KEDA's IAM role works), ALB targets healthy, ALB **not**
  reachable directly, `/api/status` 200, and **end to end**: add a monitor
  through the public API, wait for its first result (UP), delete it. An
  `eventually` helper retries checks that settle shortly after a deploy.
- Timings (74 resources each way):

  | | Round 1 | Round 2 |
  |---|---|---|
  | Apply | 11 min 05 s | ~12.5 min (clock drifting, see below) |
  | Deploy | 2 min 15 s | 2 min 34 s |
  | Checks | 58 s, all passed | 1 min 52 s, all passed |
  | Destroy | 8 min 44 s | 6 min 27 s |
  | Left behind | nothing | nothing |

  Up in ~14–15 min, down in ~6.5–9 min. EKS's control plane (~9 min) is the
  critical path up; RDS (~5 min) and CloudFront (~3 min) finish meanwhile.
  Session cost ≈ $0.40.
- **Found 1: re-running `eks-deploy.sh` failed** ("x509: certificate signed by
  unknown authority" calling the Load Balancer Controller's webhook). Its chart
  makes a new webhook certificate on every `helm upgrade`; Kubernetes trusts
  the new one at once, the running pods serve the old one for up to a minute.
  It healed by itself, but every re-run could hit it. Fix: `keepTLSSecret=true`
  (reuse the certificate). Then two re-runs in a row + checks passed.
- **Found 2: the VM's clock fell 11 minutes behind** during round 2's apply,
  so the next AWS call failed: "Signature expired" (AWS rejects requests signed
  more than 5 minutes off its time). chrony knew (`chronyc tracking`: 662 s
  slow) but by default only *steps* the clock in its first 3 updates, then
  corrects slowly (days for 11 minutes). Fix: `sudo chronyc makestep` now, and
  `makestep 1 -1` in `/etc/chrony/chrony.conf` (step whenever > 1 s off: the
  usual setting for VMs). New `scripts/check-clock.sh` compares the local clock
  with an AWS endpoint's `Date` header; dev-up/dev-down run it first, so a
  drifting clock stops them before an apply instead of 13 minutes into one.
  Re-running `dev-up.sh` then: plan "No changes", deploy, all checks passed.

## Phase 4 — Review
- Same Helm chart on kind (local, €0, also in CI) and EKS; the differences are
  two values files. Images built once by CI, deployed by commit SHA everywhere.
- On EKS: RDS (password synced from Secrets Manager by External Secrets
  Operator), real SQS + dead-letter queue, the public dashboard on the custom
  domain reaching the API via CloudFront → ALB (Terraform-owned) → pod IPs,
  workers autoscaled 1–5 on queue depth by KEDA.
- IAM: six Pod Identity roles, one per component, each verified by trying
  forbidden actions (from inside the pods, or the IAM policy simulator):
  checker (send), worker (receive + delete), ESO (one secret), vpc-cni, Load
  Balancer Controller (register targets in one target group; custom, much
  narrower than the official policy), KEDA (read the queue's message count).
  The api has no AWS access at all.
- Network: nodes in public subnets with no inbound rules (no NAT cost), the
  database reachable only from the cluster, the ALB only from CloudFront.
- Lifecycle: `dev-up.sh` / `dev-down.sh`, ~15 min up, ~7–9 min down,
  ~$0.27/hour while up, nothing left behind (checked by the script).
- Carried forward:
  - Phase 7 (prod): private nodes behind NAT; HTTPS between CloudFront and the
    ALB; don't destroy a live domain's DNS records; revisit the CI Terraform
    role.
  - The RDS password rotates every 7 days; pods read it at start (a restart,
    or a reloader, would be needed for long-running environments).
  - KEDA 2.21 is tested up to Kubernetes 1.36; we run 1.37 (works; CI watches).
  - Pinned tool and chart versions need manual updates.

## Phase 5 — Lambda checkers in 3 regions

Plan:
- [x] 1. Region-aware results (app, €0): `checks.region` column; the worker
       decides up/down **per monitor and region** (the previous result from the
       same region), so a site down from one region only alerts once for that
       region instead of flapping; the ALERT line names the region. The checker
       pod reports its region from an env var (`local` in Compose/kind). Tests;
       Compose and kind smoke tests still pass.
- [x] 2. The checker as a Lambda function (€0): `run_round` becomes one shared
       function; the pod loops over it every 60 s, a new Lambda handler calls it
       once per invocation. `scripts/build-lambda.sh` builds the zip (the code +
       its pure-Python dependencies). Unit tests; invoke the handler locally
       against Compose; CI builds and tests the zip.
- [x] 3. One region on AWS (paid session, ~$0.27/hour as before): a Terraform
       **module** `infra/modules/checker-region` (Lambda function, its log group
       with 7-day retention, an **EventBridge Scheduler** schedule `rate(1 minute)`),
       used once for eu-west-1. IAM: the function's execution role (write its
       logs, send to the queue: nothing else) and the scheduler's role (invoke
       the checker functions: nothing else). The checker pod is switched off on
       EKS. A **public target** for the Lambdas to monitor: `/target/` on our
       domain via CloudFront → ALB → the target pods (`http://target:8080/` only
       exists inside the cluster).
- [x] 4. Three regions: the module used 3 times with **provider aliases**
       (eu-west-1 Ireland, us-east-1 N. Virginia, ap-southeast-1 Singapore), all
       sending to the one queue in eu-west-1. `/status` and the dashboard show
       each monitor's latest result per region. Outage test: the target down →
       one ALERT per region.
- [x] 5. Drill: `dev-up.sh` / `dev-down.sh` cover it all; `check-dev.sh` checks
       results arrive from all 3 regions. Time it.

Out of scope: alert e-mails (SNS/SES: Phase 8, with chaos testing), "down only
if N regions agree" (a product rule; the per-region data makes it possible
later), Lambda deploys from CI (Phase 7).

Done when: the dashboard's monitors are checked every minute from 3 continents,
results flow through SQS to the workers on EKS, an outage alerts per region,
and it all goes up and down with dev-up / dev-down.

Design rules / decisions:
- **The Lambdas read the monitor list from the public API**
  (`https://pingboard.sodeep.link/api/monitors`), like any outside client:
  functions in other regions can't reach our VPC, and the API is public anyway.
- **Zip package, not a container image**: the dependencies are pure Python, so a
  zip works on Lambda as is; an image would have to be copied to ECR in every
  region.
- **Log groups created by Terraform, with retention**: otherwise Lambda creates
  them itself, they keep logs forever, and they survive `terraform destroy`
  (leftovers that cost money).
- **EventBridge Scheduler** rather than the older EventBridge rules: AWS's
  recommended service for schedules; it invokes the function through an IAM
  role (one more least-privilege role to explain).
- Cost: Lambda (3 regions × 1 invocation/minute ≈ 130,000/month even if left
  on) and Scheduler stay inside their free tiers; logs a few MB. Phase 5 adds
  ~$0 to the EKS session cost.

### Step 1 — Region-aware results (2026-12-15)
- Schema (`api/app/schema.sql`, applied by the API at startup):
  `ALTER TABLE checks ADD COLUMN IF NOT EXISTS region TEXT NOT NULL DEFAULT 'local'`
  (existing rows become `local`). The unique index is now
  `(monitor_id, region, checked_at)`: the same instant from two regions is two
  results, a duplicate delivery from one region is still ignored. A separate
  `(monitor_id, checked_at)` index serves the API's "newest first" queries.
- Worker: compares a result with the **previous result from the same region**.
  ALERT / RECOVERED lines name the region ("is DOWN from ap-southeast-1").
  Messages without a region (sent before this change) count as `local`.
- Checker: sends `region` with every result, from the optional `CHECK_REGION`
  (default `local`; on EKS `eu-west-1` via the chart's `config.checkRegion`).
  API: each check in `/monitors/{id}/checks` includes its region.
- Tests: 4 new worker tests (regions judged separately; down everywhere → one
  ALERT per region; same instant from 2 regions = 2 rows; no region = local),
  1 API test. 24 pass. Compose (48 s) and kind (1 min 32 s) smoke tests pass.
- Upgrade in place, checked twice: the test database (created 2026-12-04) and
  the kind cluster's database (43,980 checks) both got the column and the new
  indexes at API startup, no data lost.
- `/status` still shows each monitor's latest result from any region; a
  per-region view comes with the 3 regions (step 4).

### Step 2 — The checker as a Lambda function, tested locally (2026-12-15)
- `run_round()` (`jobs/app/checker.py`) is the one shared "check every monitor
  once" function: the pod calls it in a loop, the new
  `jobs/app/lambda_handler.py` once per invocation. It now returns how many
  monitors it checked (None if the API couldn't be reached); the handler then
  raises, so a failed round counts as an error in Lambda's metrics.
- The handler sends its own region (`AWS_REGION`, set by Lambda) with every
  result, and creates its SQS client for the **queue's** region (`SQS_REGION`):
  by default a client in us-east-1 would talk to us-east-1, not to the queue in
  eu-west-1. The client is created once per execution environment (cold start)
  and reused by later invocations (warm starts).
- Logging fix (`common.py`): Lambda's runtime installs its own log handler
  first, so `logging.basicConfig` did nothing and the level stayed at WARNING:
  the UP/DOWN lines would have vanished. Now the level is set explicitly.
- `scripts/build-lambda.sh` → `build/lambda/checker.zip` (492 KB): our 5 checker
  files + httpx2 and its pure-Python dependencies (`jobs/requirements-lambda.txt`;
  no boto3: Lambda's runtime has it). **Reproducible**: fixed timestamps, sorted
  entries, no .pyc, so two builds of the same code are byte-identical (checked);
  Terraform will redeploy only when the zip's hash changes.
- `scripts/lambda-local-test.sh`: the zip in AWS's official Lambda image
  (`public.ecr.aws/lambda/python:3.14`: the real runtime, Python 3.14.11, boto3
  1.43, plus the Runtime Interface Emulator that accepts invocations over HTTP),
  on the Compose network, pretending to run in us-east-1 with the queue in
  another region. Invoked once → `{"region": "us-east-1", "checked": 10}`, UP/DOWN
  lines in Lambda's log format, the result saved by the worker. Passed.
- Tests: 4 new (run_round sends one result per monitor with its region; returns
  None when the API is down; the handler reports its region; the handler fails
  the invocation when the API is down). 28 pass.
- CI: new job **Lambda package**: Compose up, then `lambda-local-test.sh`.
- shellcheck 0.12 quirk: a script *ending* in an unconditional `exit 1` after a
  loop that can `exit 0` made it report the trap's cleanup function as "never
  invoked". Restructured: break out of the loop, decide once at the end.

### Step 3 — The checker Lambda in one region, on AWS (2026-12-15)
- Terraform module `infra/modules/checker-region`: everything one region needs:
  the log group (`/aws/lambda/pingboard-dev-checker`, 7 days), the function
  (python3.14, the zip from `build-lambda.sh`, 50 s timeout: shorter than the
  1-minute schedule), its async settings (retries 0: the next round comes a
  minute later anyway), and an **EventBridge Scheduler** schedule `rate(1 minute)`.
  `infra/dev/checker.tf` uses it once, for eu-west-1; step 4 adds two more
  calls with other providers.
- IAM, two new roles (`checker.tf`):
  - `pingboard-dev-checker-lambda` (the function's execution role): write to
    its own log groups, `sqs:SendMessage` to the results queue. Nothing else:
    it can't read the queue, the secrets or S3, and can't create log groups
    (Terraform does that).
  - `pingboard-dev-checker-scheduler`: `lambda:InvokeFunction` on the checker
    functions only. Its trust policy has an `aws:SourceAccount` condition, so
    only schedules in *our* account can use it (the "confused deputy" guard).
  - Both checked with the IAM policy simulator: the allowed actions above,
    everything else denied, including invoking another function or the same
    name in another region.
  - The checker **pod** and its Pod Identity role are gone from EKS
    (`checker.enabled: false` in `values-eks.yaml`); kind and Compose keep it.
- A **public target** for the Lambdas: `https://pingboard.sodeep.link/target/`
  → CloudFront (new `/target/*` behaviour, no caching) → ALB (listener rule,
  second target group) → target pods (a second TargetGroupBinding). The ALB
  security group may now reach the pods on 8080 too. Chart 0.6.0:
  `targetGroupBindings.api` / `.target`.
- `check-dev.sh`: the public target answers 200; the end-to-end test now
  creates a monitor on the public target and waits for a result from every
  region in `terraform output checker_functions`.
- Paid session (dev-up): apply 12m17s, deploy 2m17s, checks 1m27s, total
  16m01s, all passed. dev-down: 83 destroyed in 8m06s, nothing left. Left up
  ~2 h longer than planned: ~$0.55 extra.
- What we saw:
  - The function runs every minute (about 5 s past the minute) and checks 3
    monitors in ~2 s.
  - 39 "Could not fetch monitors" errors from apply until the app was
    deployed: the schedule starts as soon as Terraform creates it, but DNS
    and then the API weren't ready yet. Expected, harmless; it fixed itself.
  - Outage test: target scaled to 0 → `ALERT monitor 5 'public target' ... is
    DOWN from eu-west-1: status=503` after 57 s; back to 1 → `RECOVERED ... is
    UP again from eu-west-1` after 58 s.
  - `http://target:8080/` is now DOWN on EKS, correctly: the Lambda runs
    outside the cluster, so the cluster-internal name doesn't resolve.
- Memory: **103 MB used of 128 MB** → raised to 256 MB (more memory also
  means more CPU on Lambda). Still free: 3 regions × every minute ≈ 65,000
  GB-seconds/month, under the free 400,000. Applied in step 4's session.
- Leftovers: the Lambda log group went away with the destroy (Terraform owns
  it). `dev-down.sh` now also counts Lambda functions and Lambda log groups in
  all 3 checker regions.
- Console note: one security group each in N. Virginia and Singapore is the
  **default VPC's default security group**: AWS creates one in every region,
  it can't be deleted and costs nothing. Not ours.

### Step 4 — Three regions (2026-12-15, AWS session 2026-12-16)
- **Provider aliases** (`infra/dev/versions.tf`): one `provider "aws"` block
  per region; the default is eu-west-1, `aws.us_east_1` already existed (the
  CloudFront certificate), `aws.ap_southeast_1` is new. The default tags moved
  into a local so all three use the same ones.
- `checker.tf`: the module called 3 times, each with
  `providers = { aws = aws.<region> }`. Three blocks, not a loop: in Terraform a
  module's provider can't come from `for_each`. What the calls share is in one
  local (`checker_shared`); `checker_regions` (used for the IAM ARNs) lists the
  same 3 regions. Same two IAM roles (IAM is global), now naming 3 functions
  and 3 log groups. Plan: 91 to add (83 + 4 per new region).
- DevOpsAdmin: no change needed (PowerUserAccess isn't limited to regions).
- `/status`: each monitor also has `regions`, the latest result from every
  region that checked it in the last 10 minutes (older ones drop out, so a
  switched-off region doesn't stay "UP" forever). SQL: `DISTINCT ON (region)`
  keeps the newest row per region, `json_agg` makes them one JSON list per
  monitor. The old fields (latest result from any region) are unchanged.
- Dashboard: a **Regions** column, one green/red tag per region; hover for the
  response time and age.
- `check-dev.sh`: also checks `/status` lists the test monitor UP from all
  regions. `dev-down.sh` already counted leftovers in all 3 regions (step 3).
- Tests: 2 new API tests (newest per region, old region dropped; never checked
  → empty list). 30 pass. Compose smoke test passes (42 s).
- Before the session: the Python dependencies were bumped by hand (#42), because
  Dependabot's #35 dated from before `jobs/requirements-lambda.txt` existed, and
  `@dependabot recreate` never started a job (Dependabot's runs show up under
  Actions → "Dependabot Updates"). Dependabot closed #35 itself after the merge
  and opened #43 (fastapi 0.168.0), merged too. GitHub's dependency graph now
  lists `jobs/requirements-lambda.txt` among the manifests it reads, so the
  next httpx2 update should cover it too (to confirm then).
- Paid session (dev-up): apply 14m48s, deploy 3m24s, checks 1m35s, total
  19m47s, all passed for 3 regions. dev-down: 91 destroyed in 6m57s; Lambda
  functions, log groups (counted by dev-down) and schedules: 0 in all 3 regions.
- What we saw:
  - Every region runs every minute, 104 MB of 256 used. A round with no
    monitors takes ~180 ms in Ireland, ~300 ms in N. Virginia and ~900 ms in
    Singapore: fetching the monitor list means a trip to the API in Ireland.
  - 34 "Could not fetch monitors" errors per region before the app was
    deployed (as in step 3: the schedules start as soon as they exist).
  - A new monitor on the public target: UP from all 3 regions within 55 s.
  - Outage: target scaled to 0 → `ALERT ... is DOWN from ap-southeast-1`,
    `... eu-west-1`, `... us-east-1` (status 503) within 44 s: exactly 3, no
    repeats. Back to 1 → 3 RECOVERED lines within 44 s. The order is simply the
    order the regions' schedules fire in.
  - Response times per region show where things live: google.ro and
    github.com ~85 ms everywhere (servers near every region); our `/target/`
    ~50 ms from Ireland, ~170 ms from N. Virginia, ~700 ms from Singapore
    (CloudFront is near, but the origin ALB is in Ireland); netflix.com
    ~2.7 s from Singapore. yahoo.com is DOWN everywhere: it answers 404/429 to
    requests from AWS addresses (it treats them as bots), not a network issue.
  - IAM, simulated with 3 regions: the Lambda role may send to the queue and
    write logs in the 3 regions only (reading/deleting messages, other regions:
    denied); the scheduler role may invoke only `pingboard-dev-checker` in the
    3 regions (another region or function: denied).
- Idea for Phase 8 (chaos): no real site is reliably "up on one continent,
  down on others", so make one: a CloudFront function on `/target/*` that
  answers 403 when `CloudFront-Viewer-Country` is Singapore (geo-blocking, as
  real sites do it) → red from ap-southeast-1 only, one ALERT from there.

### Step 5 — Drill: 3 regions up and down, one command each (2026-12-17)
- No code changes for the drill: the step 4 session (2026-12-16) was round 1,
  round 2 ran the same scripts again, from a docs-only branch with main's
  images (CI builds images for every merge, docs-only ones included).

  | | Round 1 (step 4) | Round 2 |
  |---|---|---|
  | apply (91 resources) | 14m48s | 11m33s |
  | deploy | 3m24s | 3m43s |
  | checks (all passed) | 1m35s | 2m46s |
  | **up, total** | **19m47s** | **18m02s** |
  | destroy (91 resources) | 6m57s | 6m53s |
  | left behind | nothing | nothing |

- The checks' time varies with when in the minute the 3 schedules fire:
  check-dev waits for the first result from each region.
- After round 2's checks: every region ran one round per minute, no errors.
- dev-down's leftover check covers the Lambda functions and log groups in all
  3 regions; the schedules were checked by hand in round 1 (0 everywhere).
- README updated: Phase 5 ✅, status, cost (~20 min up, ~7 down), the
  architecture diagram (the checkers read the monitor list through CloudFront).

## Phase 5 — Review
- The checker runs as a Lambda function in 3 regions (Ireland, N. Virginia,
  Singapore), every minute via EventBridge Scheduler, and sends results to the
  one SQS queue in Ireland; the workers on EKS store them. Locally (Compose,
  kind) the same code runs as a container in a loop: one `run_round` function,
  two ways to call it.
- Results are per region all the way: the `region` column, up/down judged per
  monitor and region, ALERT/RECOVERED per region, `/status` and the dashboard
  showing each region's latest result.
- Terraform: a module for one region, called 3 times with provider aliases
  (a module's provider can't come from a loop). IAM stays global: two roles
  for all regions. Log groups created by Terraform, with retention, so
  nothing survives `destroy`.
- IAM, both verified in the policy simulator: the function's role (send to the
  queue, write its own logs in the 3 regions) and the scheduler's role (invoke
  the 3 checker functions, only from our account). The checker pod's Pod
  Identity role on EKS is gone with the pod.
- Testing without AWS: the zip is reproducible and runs locally and in CI in
  AWS's own Lambda image against Compose; the AWS sessions only confirm.
- Cost: the Lambdas and schedules stay in the free tier (≈130,000 invocations
  and ≈65,000 GB-seconds a month even if left on); the session cost is still
  ~$0.27/hour, all EKS/RDS/ALB.
- Carried forward:
  - The Lambdas start before the app is deployed (schedules run as soon as
    Terraform creates them): ~35 harmless errors per region per `dev-up`.
    Fine for dev; for prod (Phase 7), create the schedules disabled and
    enable them after the deploy, or deploy the app first.
  - Every check reads the monitor list from the API in Ireland: ~0.9 s per
    round from Singapore. Fine at this size.
  - Lambda code is deployed by Terraform from a zip built on the VM; Phase 7
    moves that into CI/CD.
  - Phase 8: geo-blocking on `/target/*` (403 for Singapore only) to see a
    one-region outage; alert e-mails (SNS/SES).
  - Still open from Phase 4: private nodes and HTTPS to the ALB (Phase 7), the
    RDS password reloader, pinned versions updated by hand.

## Phase 6 — Monitoring: Ansible, Prometheus, Grafana

Plan:
- [x] 1. App metrics (€0): the API gets `/metrics` in Prometheus' text format:
       gauges computed from Postgres (each monitor's up/down and response time
       per region, the age of each region's latest result), so any API pod
       gives the same answer and Prometheus can scrape it through the public
       URL. Tests.
- [x] 2. Ansible basics, locally (€0): `ansible/` in this repo (same layout as
       the existing lab project: ansible.cfg, inventory, roles, playbooks,
       requirements.yml with pinned collections), ansible-lint in lint.sh/CI.
       Roles: `common` (baseline), `node_exporter`, `prometheus`,
       `blackbox_exporter`, `grafana`. Binaries from the official releases,
       verified by SHA-256; Grafana from its signed apt repository; systemd
       units from templates; handlers restart only what changed. Run twice
       against a local VM: the second run must report **0 changed**
       (idempotence).
- [x] 3. The box on AWS (paid session): Terraform `infra/dev/monitoring.tf`: a
       small ARM EC2 instance (Ubuntu LTS) in a public subnet of the dev VPC,
       SSH only from your current IP (looked up at apply time, never
       committed), no other inbound port; Grafana and Prometheus reached
       through an **SSH tunnel**. Ansible finds the box through the **aws_ec2
       dynamic inventory** (by tag), not a hard-coded IP. IAM: an instance
       profile role for the box (step 4's CloudWatch reads, nothing else);
       the TerraformCaller policy gets the instance-profile permissions (you
       apply that as root).
- [x] 4. AWS metrics: CloudWatch → Prometheus through an exporter (YACE):
       SQS queue depth and age + the DLQ, the Lambdas in all 3 regions
       (invocations, errors, duration), ALB 5xx and latency, RDS CPU and
       connections. Grafana dashboards as code (JSON in the repo, provisioned
       by Ansible): app, AWS, the box itself.
- [x] 5. Drill: `dev-up.sh` runs the playbook after the deploy,
       `check-dev.sh` checks every Prometheus target is UP and Grafana
       answers; up and down twice, timed. README, review, release.

Out of scope: alerting rules and notifications (Phase 8, with chaos
testing), long-term metrics storage (the box is destroyed with the dev stack;
dashboards are code, data is disposable), scraping pods inside the cluster
directly (needs cluster credentials on the box; the API's `/metrics` covers
the app).

Done when: one `dev-up` brings up the monitoring box configured by Ansible,
Grafana shows the app (per monitor and region), the AWS services and the box,
the playbook is idempotent, and `dev-down` leaves nothing.

Design rules / decisions:
- **Ansible configures, Terraform creates**: Terraform makes the instance, its
  network and IAM; Ansible everything inside it. Re-running either is safe.
- **No open ports but SSH, and SSH only from your IP**: Grafana (3000) and
  Prometheus (9090) listen on localhost; `ssh -L` brings them to the VM.
- **Pinned and verified**: exporter and Prometheus versions pinned in role
  defaults with their SHA-256; collections pinned in requirements.yml.
- Cost: t4g.small (~$0.02/hour) + its public IPv4 ($0.005/hour) + a small EBS
  volume; CloudWatch API reads by the exporter (GetMetricData is ~$0.01 per
  1,000 metrics: a few cents per session at a 5-minute interval). The session
  goes from ~$0.27 to ~$0.30/hour.

### Step 1 — App metrics: the API's `/metrics` (2026-12-17)
- `prometheus-client` 0.27.0 (Prometheus' official Python client) in the API.
  `GET /metrics` serves the **text exposition format**: one
  `name{label="value"} number` line per time series, plus `# HELP` / `# TYPE`
  lines. Prometheus fetches ("scrapes") it on a schedule and stores the values.
- `api/app/metrics.py`: a **custom collector**: the registry calls its
  `collect()` on every scrape, which reads the same data as `/status`:
  - `pingboard_monitors`: number of monitors
  - `pingboard_monitor_up{monitor_id, monitor, region}`: 1 up, 0 down
  - `pingboard_monitor_response_seconds{...}`: base units (seconds), the
    Prometheus convention; missing when there was no response
  - `pingboard_monitor_last_check_timestamp_seconds{...}`: *when*, not *how
    long ago* (also a convention: the age is `time() - ...` in a query)
- Why from Postgres and not counters in memory: on EKS several API pods sit
  behind the ALB, and Prometheus (outside the cluster, through CloudFront)
  reaches a random one each time; in-memory numbers would jump between pods.
  For the same reason it uses its own registry, without the default
  per-process metrics.
- A region that stops reporting disappears from the metrics after 10 minutes
  (the `/status` window): in PromQL that's a missing series, which an alert
  rule can catch later with `absent()` (Phase 8).
- Public like `/status` (same data). CloudFront doesn't cache `/api/*`, so
  each scrape gets fresh numbers. `check-dev.sh` checks it through CloudFront.
- Tests: 2 new (values per monitor and region, parsed with the client's own
  parser; nothing per region before the first check). 32 pass. Lint and the
  Compose smoke test pass.

### Step 2a — Ansible: the `ansible/` folder, `common` + `node_exporter` on vm1 (2026-12-17)
- Tools: ansible-core 2.22.1 and ansible-lint 26.11.1 pinned in
  `requirements-dev.txt` (the venv's `ansible-*` come before apt's 2.20 in
  PATH). `lint.sh` (and so CI) runs ansible-lint with the **production**
  profile, the strictest built-in one: fully qualified module names, every
  task named, explicit file modes...
- `ansible/`, same layout as the lab project: `ansible.cfg` (read from the
  current directory, so run from `ansible/`), `inventory/local.yml` (group
  `monitoring` = vm1, 192.168.56.11, from the Ansible lab), `playbooks/`,
  `roles/`. Two changes from the lab's config: `StrictHostKeyChecking=accept-new`
  instead of no host key checking (trust a new host once, refuse if its key
  changes), and `pipelining` (faster).
- Access: this VM got its own SSH key; vm1 accepts keys only, so the public key
  went into vm1's `authorized_keys` through the lab's control node (.10).
  Sudo on vm1 asks for a password: `-K`.
- Role `common`: base packages, package list refreshed at most hourly (so a
  re-run isn't a change).
- Role `node_exporter`, the pattern every Prometheus component will follow:
  system user → download with **SHA-256 checksum** (amd64/arm64 picked from
  the `architecture` fact) → unpack (`creates:`: only once) → binary + hardened
  systemd unit from a **template** → both **notify a handler** that restarts
  only on change → started and enabled → `flush_handlers` → check it answers
  on `127.0.0.1:9100`. Settings in `defaults/` (overridable), computed values
  in `vars/`.
- Run on vm1: first run `changed=7` (plus the handler), second run
  **`changed=0`**: idempotent. node_exporter active, serving `node_load1`,
  `node_memory_MemAvailable_bytes`, ...
- Harmless warnings seen: a `CryptographyDeprecationWarning` printed by
  ansible-core itself (DSA key support in a library it imports; not our code),
  and "remote_tmp did not exist" (Ansible creating `/root/.ansible/tmp` on the
  first `become` run; once).

### Step 2b — Role `prometheus` on vm1 (2026-12-17)
- Prometheus 3.17.0, same install pattern as node_exporter (checksum per CPU
  type, system user, hardened systemd unit), plus:
  - two directories created in one **loop**: `/etc/prometheus` (root writes
    the config, prometheus reads) and `/var/lib/prometheus` (its data; the
    only writable path in the unit). Retention 7 days, localhost only.
  - the config from a template with **`validate: promtool check config %s`**:
    Ansible renders it to a temp file, promtool checks it, only then is it
    installed.
  - two handlers: **restart** (new binary or unit) and **reload** (config:
    systemd's `ExecReload` sends SIGHUP, Prometheus re-reads its config
    without stopping).
- Scrape jobs: `prometheus` (itself), `node` (node_exporter), `pingboard` (the
  API's `/metrics`, every 30 s). The API's address is a role default (the
  public URL, for AWS) **overridden in the local inventory** (the Compose
  stack on this VM, `http://192.168.56.9:8081/api/metrics`).
- Tried on vm1: install, then a second run with `changed=0`;
  `-e prometheus_scrape_interval=20s` → config changed, "Reload prometheus"
  (no restart); `-e prometheus_scrape_interval=banana` → promtool rejected the
  temp file ("not a valid duration string"), the task failed with nothing
  changed, Prometheus kept running on the old config; a normal run restored
  15 s (reload again).
- Through an SSH tunnel (`ssh -N -L 9090:127.0.0.1:9090 vm1`): all 3 targets
  UP; `pingboard_monitor_up` has 9 series (one per monitor, region `local`).
- Reminder: activate the venv first, or `ansible-playbook` is apt's 2.20.

### Step 2c — Roles `blackbox_exporter` + `grafana` on vm1 (2026-12-18)
- **blackbox_exporter** 0.30.0: probes URLs from the outside (HTTP status,
  duration, TLS certificate expiry), the same way a visitor would. Its config
  (module `http_2xx`) is checked with `blackbox_exporter --config.check`
  before it's installed.
- Prometheus job `blackbox` uses **relabeling**: the URLs are listed as
  targets, and the relabel rules turn each one into a request to
  `127.0.0.1:9115/probe?module=http_2xx&target=<url>`, keeping the URL as the
  `instance` label. Locally: the Compose dashboard, `/api/health` and
  github.com (for TLS metrics); on AWS, the public site (role defaults).
- **Grafana** 13.4.0:
  - from Grafana's **signed apt repository** (`deb822_repository` with
    `signed_by`), version pinned and put on **hold** so `apt upgrade` can't
    move it
  - settings as `GF_*` variables in `/etc/grafana/pingboard.env` (root:grafana
    0640), loaded by a **systemd drop-in**: extends the package's unit without
    editing it, so upgrades don't overwrite it; listens on localhost only
  - **provisioned** from files: the Prometheus data source and two dashboards
    (folder "Pingboard": *Pingboard* and *Monitoring box*), read-only in the
    UI; changes go through the JSON in the repo
  - the admin password comes from `GRAFANA_ADMIN_PASSWORD` (never in the
    repo; tasks that touch it are `no_log`); Grafana only applies it at its
    first start
  - the role ends by asking Grafana to test its data source: proves the whole
    chain Grafana → Prometheus works
- On vm1: first run `changed=23`, second `changed=0`. Prometheus: 6 targets
  UP in 4 jobs, the 3 probes `probe_success = 1`. Through the tunnel
  (`-L 3000:... -L 9090:...`): both dashboards show data; `docker compose stop
  target` turned the target red in the state timeline and "Down right now"
  went up by 1 (3 other monitors were down on purpose), then green again.
- Seen by accident: the laptop froze, VirtualBox stopped both VMs, and Grafana
  shows a **gap**, not red: no scrape, no data. "No data" isn't "down", so
  alerting on silence (`absent()`, age of the latest result) stays on the
  Phase 8 list.

### Step 3a — The box in Terraform, the dynamic inventory (2026-12-18; not applied yet)
- `infra/dev/monitoring.tf`: a `t4g.small` (ARM, 2 GB) with Ubuntu 26.04 LTS
  (image ID from Canonical's public SSM parameter; `ignore_changes = [ami]`
  so a new image mid-session doesn't replace the box), in public subnet 0,
  IMDSv2 required, encrypted 10 GB gp3, tags `Name` + `Role=monitoring`.
  - Security group: inbound **only 22 from your IP /32**, looked up at plan
    time by the `http` data source (new provider `hashicorp/http`:
    `https://checkip.amazonaws.com`, with a postcondition that it's an IPv4
    address). The IP lives only in the state, not in the repo.
  - Key pair from `~/.ssh/id_ed25519.pub`; Ansible logs in as `ubuntu`.
  - IAM: role `pingboard-dev-monitoring` (trust: ec2.amazonaws.com, PowerUser
    boundary, **no permissions yet**: step 4 adds CloudWatch reads) inside an
    **instance profile** (the wrapper EC2 needs to take a role).
  - Outputs: the public IP and the ready-made tunnel command.
- `TerraformCaller-Pingboard`: new statement
  `ManagePingboardInstanceProfiles` (create/delete/tag instance profiles,
  add/remove their role, only `instance-profile/pingboard-*`). Putting a role
  into a profile also needs `iam:PassRole` on it, already limited to
  `pingboard-*`. `check-permissions.sh`: 2 new allowed, 2 new denied checks.
- `ansible/inventory/aws_ec2.yml`: **dynamic inventory** (plugin
  `amazon.aws.aws_ec2`): asks EC2 at run time for running instances tagged
  `Project=pingboard`, `Role=monitoring`; names them by their `Name` tag,
  `ansible_host` = public IP, group `monitoring` from the tag. Collection
  pinned in `ansible/requirements.yml` (`amazon.aws` 12.2.0,
  `ansible-galaxy collection install -r requirements.yml`).
  `use_deprecated_tags: false` (the host variable is `ec2_tags`).
- `dev-down.sh` also counts EC2 instances tagged `Project=pingboard`.
- `-target` lesson, from a read-only plan: `-target=aws_instance.monitoring`
  alone gave 8 resources, without the SSH rule, the internet gateway and the
  route table (they point **to** the instance's security group/VPC, not the
  other way round, and `-target` only follows references outward). A box with
  no SSH and no way out. With those targeted too: 14 resources.
- Snap terraform, like snap aws: output redirected to a file can come out
  empty; `out=$(terraform ...)` works.

### Step 3b — Instance profiles for TerraformCaller (2026-12-18)
- New policy version pasted as root; proven by the apply in 3c (creating
  `pingboard-dev-monitoring`'s instance profile needs it).

### Step 3c — The box alone on AWS (2026-12-18)
- `terraform apply` with 4 `-target`s: 14 resources (VPC, subnets, internet
  gateway, routes, security group + 2 rules, key pair, role, instance
  profile, instance). Nothing else of the dev stack.
- `ansible-inventory -i inventory/aws_ec2.yml --graph` found
  `pingboard-dev-monitoring` in `@monitoring`; the same playbook as on vm1,
  now on Ubuntu 26.04 ARM, as `ubuntu` (passwordless sudo, no `-K`). Second
  run: `ok=37 changed=0`.
- `dev-down.sh`: 14 destroyed in 0m35s, every count 0 (EC2 instances
  included).
- Not seen by eye: the box's Grafana. The vm1 tunnel from step 2c was still
  running in another terminal and held local ports 3000/9090, so the AWS
  tunnel failed ("bind: Address already in use", but ssh stays connected) and
  the browser showed vm1's Grafana. The role's own last check (Grafana tests
  its Prometheus data source) passed on the box. Seen properly in step 4,
  with the full stack. Fix for later: the AWS tunnel on its own local ports.

### Step 4a — AWS metrics through YACE, written (2026-12-18; not applied yet)
- Role `yace` (YACE 0.69.0, checksum per CPU type, system user, hardened
  unit, `-labels-snake-case`, `-disable-account-alias-lookup`). Config from
  a template, checked by `yace verify-config` before it's installed (a made-up
  `AWS/Banana` is rejected: "Service is not in known list"). Restart on change:
  YACE only holds a cache.
  - Discovery jobs: find resources tagged `Project=pingboard` through the
    Resource Groups Tagging API, then ask CloudWatch for their metrics.
    SQS (queue + DLQ: waiting, age of the oldest, sent, deleted), Lambda in
    3 regions (invocations, errors, throttles, duration), ALB (requests, 5xx
    from the ALB and from the pods, response time), RDS (CPU, connections,
    free memory, free storage). 1-minute data points, 5 minutes back
    (CloudWatch publishes 1-3 minutes late), one metric per queue / function
    / load balancer / database (`dimensionNameRequirements`).
  - Every 2 minutes: ~25 metrics × 30/hour ≈ $0.01/hour of GetMetricData.
    Prometheus scrapes YACE's cache every 60 s (no AWS requests).
  - Metric names checked against YACE's naming code (e.g. `HTTPCode_ELB_5XX_Count`
    → `aws_applicationelb_httpcode_elb_5_xx_count_sum`).
- Off on vm1 (no AWS credentials): `yace_enabled: false` and
  `prometheus_yace_targets: []` in the local inventory; the playbook runs the
  role with `when: yace_enabled`, the Prometheus template adds the `yace` job
  only if there are targets.
- IAM: the box's role gets its first policy (inline,
  `pingboard-dev-monitoring`): `tag:GetResources`, `cloudwatch:ListMetrics`,
  `GetMetricData`, `GetMetricStatistics`. Read-only; these actions can't be
  limited to resources (only `*`), so a condition limits them to our 3
  regions (`aws:RequestedRegion`). Credentials reach YACE through the
  metadata service (IMDSv2): no keys on the box.
- Grafana: third dashboard **AWS services** (17 panels): queue, DLQ, Lambda
  errors and 5xx at a glance; queue depth/age/in-out; Lambda invocations,
  errors, duration per region; ALB requests, 5xx, response time; RDS.
- The AWS tunnel moved to local ports 3001/9091 (the vm1 tunnel keeps
  3000/9090).

### Step 4b — The full stack with the monitoring box, on AWS (2026-12-18)
- `dev-up.sh` (box included): apply 11m15s, deploy 2m14s, checks 3m46s
  (passed), total 17m15s.
- IAM policy simulator on `pingboard-dev-monitoring` (read-only): allowed
  `GetMetricData` in eu-west-1 and ap-southeast-1, `tag:GetResources` in
  us-east-1; implicitDeny for `ListMetrics` in eu-central-1, `PutMetricData`,
  `sqs:ReceiveMessage`, `rds:DescribeDBInstances`, `iam:ListAccountAliases`.
- Playbook with the dynamic inventory: first run `changed=47`, second
  `changed=0`. Prometheus on the box: 7 targets UP (prometheus, node,
  pingboard via the public URL, 3 blackbox probes of the site, yace).
- YACE found every tagged resource: the 3 checker Lambdas (1 invocation/min
  each, 0 errors; ~171 ms eu-west-1, ~303 ms us-east-1, ~863 ms
  ap-southeast-1), the ALB, RDS (~5% CPU, 2 connections), both queues.
  Metric and label names as the dashboard expects.
- A puzzle: SQS "sent" was 0 although the Lambdas ran every minute. Asking
  CloudWatch directly showed 1-2/min until check-dev deleted its test
  monitor, then 0: with **no monitors** the checkers run but send nothing.
  The dashboard was right.
- Monitor URLs must be reachable from the Lambdas: `http://target:8080/` is
  the Compose-internal name (doesn't resolve on AWS); the public one is
  `https://pingboard.sodeep.link/target/`.
- Outage (target scaled to 0 at 23:19:04 UTC, back to 1 at 23:24:58):
  3 ALERTs (eu-west-1 +20 s, ap-southeast-1 +27 s, us-east-1 +33 s), all
  `status=503` (ALB with no pod behind `/target/`); a few minutes later YACE
  showed the ALB's own 5xx: 7 of 15 requests in a minute (0 before; every
  request to `/target/` counts, not only the checkers'). 3 RECOVERED within
  39 s of the scale-up.
- Two dashboard bugs, found by looking at the outage:
  - The "Load balancer 5xx" tile showed 0. It added ALB 5xx + pod 5xx, and
    the pod series **doesn't exist**: CloudWatch creates a 5xx metric only
    after the first 5xx. In PromQL `A + <nothing>` is nothing, so the query
    fell through to `or vector(0)`.
  - Fixed with `or` per side, the 15-minute sum said 72: `sum_over_time`
    adds every Prometheus sample, and YACE's values repeat (scraped every
    60 s, refreshed every 120 s). Both tiles now show the **worst minute**
    (`max_over_time`): 8.
  - The tail: the ALB 5xx series went 0 → 8 three minutes after the outage
    began, and stayed at 7 for ~5 minutes after recovery. The ALB publishes
    5xx only when there are any; YACE exports the newest point of its
    5-minute window, so after recovery that's still the old 7 until it ages
    out (then `nilToZero` → 0). The AWS dashboard is for trends; outages in
    real time are the app's own dashboard.
- `dev-down.sh`: 99 destroyed in 7m13s (91 before Phase 6 + the box and
  its pieces), every count 0, EC2 instances included.

### Step 5a — The box in the one-command stack (2026-12-20)
- `dev-up.sh`:
  - **Prerequisites first**, before anything costs money:
    `GRAFANA_ADMIN_PASSWORD` set (12+ characters) and the venv active
    (`ansible-playbook` from `.venv`). Tried both: each stops with the fix to
    type. (`${VAR:-}`: with `set -u` a bare unset variable would abort.)
  - New timed stage **monitoring** between deploy and checks: pinned
    collections, `ssh-keygen -R <box IP>` (AWS reuses public IPs; a new box
    on an old IP has a different host key, which ssh refuses as a possible
    man-in-the-middle; `accept-new` only accepts *unknown* hosts), then the
    playbook with the dynamic inventory. A failure still runs the checks and
    prints the summary (`( a && b ) || monitoring=FAILED`: inside `|| ...`
    `set -e` is off, hence `&&`).
  - Summary: the monitoring time and the tunnel command; cost now ~$0.30/hour.
- `check-dev.sh`, new last section **Monitoring box**: running with IMDSv2
  required; SSH works; ports 3000 and 9090 NOT reachable from the internet;
  on the box (over SSH): every Prometheus target UP (7+, retried up to 2
  minutes), Grafana healthy, YACE has 3 checker Lambdas.

### Step 5b — Drill: the whole stack with the monitoring box, up and down twice (2026-12-20)
| Round | apply | deploy | monitoring | checks | total up | destroy |
|---|---|---|---|---|---|---|
| 1 | 13m15s | 3m44s | 3m12s (ok) | 2m06s (passed) | 22m17s | 6m26s (99, all 0) |
| 2 | 11m34s | 2m18s | 3m00s (ok) | 2m01s (passed) | 18m53s | 7m22s (99, all 0) |

Both rounds passed every check on the first try, the new monitoring section
included. The playbook on a fresh box takes ~3 minutes of the ~20.

## Phase 6 — Review
- A monitoring box on EC2 (t4g.small, Ubuntu 26.04 ARM), created by
  Terraform and configured by Ansible: Prometheus, Grafana, node_exporter,
  blackbox_exporter, YACE. **Terraform creates, Ansible configures**; both
  are safe to re-run, and the playbook's second run reports 0 changed.
- What it watches: the app (the API's `/metrics`: every monitor's up/down,
  response time and latest result per region, computed from Postgres so any
  pod gives the same answer), the site from outside (blackbox probes, TLS
  expiry), AWS (YACE: SQS + DLQ, Lambda in 3 regions, ALB, RDS), the box.
  Three dashboards provisioned as code.
- Ansible, learned on a local VM first: roles (defaults, vars, tasks,
  handlers, templates, files), handlers that restart or only reload,
  `validate:` before a config is installed, checksums on every download, a
  signed apt repository with a version hold, a systemd drop-in, `no_log`
  for secrets, inventory overrides, a role switched off per inventory, and
  the aws_ec2 **dynamic inventory**.
- Security: SSH only from the admin's IP (looked up at plan time, never in
  the repo), everything else through an SSH tunnel; IMDSv2; the box's role
  reads CloudWatch metrics only, in our 3 regions (policy simulator: 3
  allowed, 5 denied); TerraformCaller grew one statement (instance profiles,
  `pingboard-*` only).
- Lessons:
  - "No data" isn't "down": a frozen VM left a gap, not red; CloudWatch
    doesn't publish 5xx when there are none, so a missing series broke `A + B`
    and a stale point kept an outage on screen ~5 minutes longer.
  - Grafana applies the admin password from the environment only at its
    first start; afterwards it lives in its database.
  - `-target` follows references outward only: alone it left out the SSH rule
    and the routes.
  - Two tunnels, one port: the AWS tunnel moved to 3001/9091.
- Cost: the box adds ~$0.023/hour and YACE ~$0.01/hour: ~$0.30/hour per
  session. Drill: ~19–22 minutes up (the playbook ~3 minutes), ~6½–7½ down.
- Carried forward:
  - Alerting rules and notifications (Prometheus/Alertmanager or Grafana
    alerts, SNS/SES), including alerts on silence (`absent()`, age of the
    latest result): Phase 8, with chaos testing.
  - The AWS dashboard lags by minutes (CloudWatch's delay + YACE's interval):
    fine for trends, not for paging.
  - Metrics are lost with the box at every `dev-down` (by design: dashboards
    are code, data is disposable). Long-term storage is out of scope.
  - Grafana's admin password isn't enforced on an existing install (the role
    could reset it when its check gets 401).
  - Ansible runs from the VM; in Phase 7 it could run in CI (OIDC
    credentials, the SSH key as a secret, the runner's IP in the security
    group).
  - Still open: Lambda schedules start before the deploy, Lambda deploys in
    CI, private nodes, HTTPS to the ALB (Phase 7); geo-blocking test, SNS/SES
    (Phase 8); the RDS password reloader; pinned versions updated by hand.

## Phase 7 — Continuous delivery: staging + prod, from GitHub Actions

Today CI stops at "images in ECR" and environments come up from this VM
(`dev-up.sh`). Phase 7: GitHub Actions plans, creates, deploys and destroys,
to **two environments, staging and prod**, separate stacks from the same
Terraform code. Our environments are ephemeral (up for a session, then
destroyed), so "deploy on merge" means: deploy to staging **if it's up**,
then to prod after staging's checks pass **and a human approves**.

Decisions (2026-12-23):
- **Two separate stacks** (own VPC, EKS, RDS, queue, Lambdas, monitoring box,
  domain), not one cluster with two namespaces: a broken staging can't touch
  prod. Usually only one is up; both only for the promotion test.
- **Everything moves to GitHub Actions, in steps.** The scripts stay (CI calls
  them; they also work from the VM).

Plan:
- [ ] 1. One Terraform root, many environments (€0 + one paid session):
       `infra/dev` → `infra/env`, the backend's bucket/key per environment
       (`backends/<env>.hcl`, *partial backend configuration*) and the values
       per environment (`envs/<env>.tfvars`: name, domain
       `staging.pingboard.sodeep.link` / `pingboard.sodeep.link`, VPC range).
       Everything named and tagged per environment; the Ansible inventory and
       YACE also select by `Environment`. Scripts take the environment:
       `scripts/env-up.sh staging` (`dev-up.sh` and friends renamed). The dev
       state is empty (destroyed), so nothing to migrate. Verify: read-only
       plans for both, then staging up and down once.
- [ ] 2. `terraform plan` on every PR (€0): a CI job posts the plan of staging
       to the PR. IAM: role `pingboard-ci-plan`, read-only, trusted by this
       repo's pull requests only; state read without taking the lock. The
       admin IP (Phase 6's SSH rule) becomes a variable, so a plan from a CI
       runner doesn't try to change it.
- [ ] 3. Environments up/down from GitHub (paid): **GitHub Environments**
       `staging` and `prod` (prod: you as required reviewer); a manual
       workflow `env-up` / `env-down` with the environment as input, running
       Terraform, the deploy, Ansible and the checks. IAM: one apply role per
       environment, trusted only by workflows running in that GitHub
       Environment (OIDC `sub` = `repo:…:environment:prod`): a PR or another
       branch can never get prod credentials. Secrets (Grafana password, SSH
       key for Ansible) as environment secrets.
- [ ] 4. CD on merge (paid): after `build` on main, deploy the new images
       (and the Lambda code, built in CI) to staging if it's up, run the
       checks, then prod after your approval. IAM: deploy roles per
       environment that can only deploy (EKS access entry, update the
       Lambdas), not change infrastructure. Lambda schedules created disabled
       and enabled after the deploy (no more ~35 startup errors per region).
- [ ] 5. HTTPS between CloudFront and the ALB (€0 code, verified in the
       drill): an ACM certificate (free) for the ALB's own name, CloudFront
       connects with HTTPS only.
- [ ] 6. Drill: staging up from GitHub, merge a visible change → staging
       deploys itself → approve → prod; both down from GitHub; timed. README,
       review, release.

Out of scope: private EKS nodes (they need a NAT gateway, ~$35/month if left
on, or VPC endpoints); blue/green or canary releases; a permanent prod.

Cost: steps 1, 2, 5 are code (CI is free for public repos); a few sessions at
~$0.30/hour per environment, one at ~$0.60/hour with both up (the promotion
test, ~1 hour).
