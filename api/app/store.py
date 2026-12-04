"""Temporary in-memory storage.

Step 4 replaces this file with Postgres. Everything else in the API only calls
these functions, so nothing else has to change when the storage does.
Data here is lost when the process restarts, which breaks the "containers hold
no state" rule; that's exactly why it's temporary.
"""

from datetime import datetime, timezone

from app.models import Check, Monitor

_monitors: dict[int, Monitor] = {}
_checks: list[Check] = []
_next_monitor_id = 1
_next_check_id = 1


def _now() -> datetime:
    return datetime.now(timezone.utc)


def list_monitors() -> list[Monitor]:
    return list(_monitors.values())


def get_monitor(monitor_id: int) -> Monitor | None:
    return _monitors.get(monitor_id)


def create_monitor(name: str, url: str) -> Monitor:
    global _next_monitor_id
    monitor = Monitor(id=_next_monitor_id, name=name, url=url, created_at=_now())
    _monitors[monitor.id] = monitor
    _next_monitor_id += 1
    return monitor


def delete_monitor(monitor_id: int) -> bool:
    global _checks
    if _monitors.pop(monitor_id, None) is None:
        return False
    _checks = [c for c in _checks if c.monitor_id != monitor_id]
    return True


def add_check(monitor_id: int, status_code: int | None, response_ms: int | None, is_up: bool) -> Check:
    """Only used by tests for now; the worker will write checks from step 6."""
    global _next_check_id
    check = Check(
        id=_next_check_id,
        monitor_id=monitor_id,
        checked_at=_now(),
        status_code=status_code,
        response_ms=response_ms,
        is_up=is_up,
    )
    _checks.append(check)
    _next_check_id += 1
    return check


def list_checks(monitor_id: int, limit: int) -> list[Check]:
    """Newest first."""
    mine = [c for c in _checks if c.monitor_id == monitor_id]
    return sorted(mine, key=lambda c: c.checked_at, reverse=True)[:limit]


def reset() -> None:
    """Wipe everything (used between tests)."""
    global _next_monitor_id, _next_check_id
    _monitors.clear()
    _checks.clear()
    _next_monitor_id = 1
    _next_check_id = 1
