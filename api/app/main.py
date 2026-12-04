"""Pingboard API: the HTTP endpoints. """

from fastapi import FastAPI, HTTPException, Query, status

from app import store
from app.models import Check, Monitor, MonitorCreate, MonitorStatus

app = FastAPI(title="Pingboard API")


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
    result = []
    for m in store.list_monitors():
        latest = store.list_checks(m.id, limit=1)
        last = latest[0] if latest else None
        result.append(
            MonitorStatus(
                id=m.id,
                name=m.name,
                url=m.url,
                is_up=last.is_up if last else None,
                last_checked_at=last.checked_at if last else None,
                response_ms=last.response_ms if last else None,
            )
        )
    return result
