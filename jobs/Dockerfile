# syntax=docker/dockerfile:1
# Pingboard jobs image: ONE image, two programs.
#   checker:  python -m app.checker   (default CMD below)
#   worker:   python -m app.worker    (step 6; Compose overrides `command:`)
# Build from the jobs/ folder:  docker build -t pingboard-jobs ./jobs

# ---------- Stage 1: builder ----------
FROM python:3.14-slim AS builder
# Venv without pip; the base image's pip installs into it (see api/Dockerfile for details).
RUN python -m venv --without-pip /opt/venv
WORKDIR /build
COPY requirements.txt .
RUN pip --python /opt/venv/bin/python install --no-cache-dir -r requirements.txt

# ---------- Stage 2: runtime ----------
FROM python:3.14-slim AS runtime
ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PATH="/opt/venv/bin:$PATH"
# Non-root user + no pip in the shipped image (see api/Dockerfile).
RUN useradd --create-home --uid 10001 appuser \
    && python -m pip uninstall --yes pip
WORKDIR /app
COPY --from=builder /opt/venv /opt/venv
COPY app/ ./app/
# Numeric UID, not the name: Kubernetes' runAsNonRoot can only verify a number.
USER 10001

# No EXPOSE: nothing connects TO the checker/worker; they only make outgoing calls.
# No HEALTHCHECK: there's no HTTP server to ask. If the process dies, the
# container stops, and Compose/Kubernetes see that directly.
CMD ["python", "-m", "app.checker"]
