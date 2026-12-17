"""Pingboard API: the HTTP endpoints."""

import os
from contextlib import asynccontextmanager

from fastapi import FastAPI, HTTPException, Query, Response, status
from prometheus_client import CONTENT_TYPE_LATEST, generate_latest

from app import metrics, store
from app.models import Check, Monitor, MonitorCreate, MonitorStatus


@asynccontextmanager
async def lifespan(app: FastAPI):
    """Runs once at startup (before `yield`) and once at shutdown (after it)."""
    # os.environ[...] (not .get) on purpose: if DATABASE_URL is missing the app
    # crashes at startup with a clear KeyError instead of failing later.
    store.init(os.environ["DATABASE_URL"])
    yield
    store.close()


app = FastAPI(title="Pingboard API", lifespan=lifespan)


@app.get("/health")
def health() -> dict:
    """Liveness check used by Docker (and later Kubernetes) to see if we're alive."""
    return {"status": "ok"}


@app.get("/monitors")
def list_monitors() -> list[Monitor]:
    return store.list_monitors()


@app.post("/monitors", status_code=status.HTTP_201_CREATED)
def create_monitor(body: MonitorCreate) -> Monitor:
    return store.create_monitor(name=body.name, url=str(body.url))


@app.get("/monitors/{monitor_id}")
def get_monitor(monitor_id: int) -> Monitor:
    monitor = store.get_monitor(monitor_id)
    if monitor is None:
        raise HTTPException(status_code=404, detail="Monitor not found")
    return monitor


@app.delete("/monitors/{monitor_id}", status_code=status.HTTP_204_NO_CONTENT)
def delete_monitor(monitor_id: int) -> None:
    if not store.delete_monitor(monitor_id):
        raise HTTPException(status_code=404, detail="Monitor not found")


@app.get("/monitors/{monitor_id}/checks")
def list_checks(monitor_id: int, limit: int = Query(default=50, ge=1, le=500)) -> list[Check]:
    """Check history for one monitor, newest first."""
    if store.get_monitor(monitor_id) is None:
        raise HTTPException(status_code=404, detail="Monitor not found")
    return store.list_checks(monitor_id, limit)


@app.get("/status")
def public_status() -> list[MonitorStatus]:
    """Public summary: every monitor with its latest result."""
    return store.status_summary()


@app.get("/metrics", include_in_schema=False)
def prometheus_metrics() -> Response:
    """Prometheus scrape endpoint (text format), computed from the database."""
    return Response(generate_latest(metrics.registry), media_type=CONTENT_TYPE_LATEST)
