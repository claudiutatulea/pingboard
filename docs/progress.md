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
