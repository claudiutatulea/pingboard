# syntax=docker/dockerfile:1
# Pingboard API image. Build from the api/ folder:
#   docker build -t pingboard-api ./api

# ---------- Stage 1: builder — install dependencies into a virtualenv ----------
FROM python:3.14-slim AS builder

# A venv in a fixed path is easy to copy into the next stage as one folder.
RUN python -m venv /opt/venv
ENV PATH="/opt/venv/bin:$PATH"
WORKDIR /build

# Copy ONLY the requirements first: this layer (and the slow pip install below)
# is cached and reused until requirements.txt itself changes.
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt


# ---------- Stage 2: runtime — what actually ships ----------
FROM python:3.14-slim AS runtime

# PYTHONUNBUFFERED: print logs immediately (to stdout) instead of buffering them.
# PYTHONDONTWRITEBYTECODE: don't write .pyc files into the container.
ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PATH="/opt/venv/bin:$PATH"

# Create an unprivileged user with a fixed UID (handy for Kubernetes securityContext later).
RUN useradd --create-home --uid 10001 appuser

WORKDIR /app

# Take the installed packages from the builder; leave everything else behind.
COPY --from=builder /opt/venv /opt/venv
# Copy the code last: it changes most often, so it should be the last layer.
COPY app/ ./app/
# Uvicorn's default logging config with one change: server logs go to stdout
# (uvicorn's default is stderr). Container logs belong on stdout.
COPY logging.json .

# Numeric UID, not the name: Kubernetes' runAsNonRoot can only verify a number.
USER 10001

EXPOSE 8000

# Docker runs this every 30s; after 3 failures the container is marked "unhealthy".
# The slim image has no curl, so we use Python's standard library.
HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
    CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://localhost:8000/health', timeout=2)"]

# Exec form (a JSON list): uvicorn runs as PID 1 and receives stop signals directly,
# so `docker stop` shuts it down cleanly instead of killing it after 10s.
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000", "--log-config", "logging.json"]
