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
