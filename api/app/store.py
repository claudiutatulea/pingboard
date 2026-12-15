"""Postgres storage.

The rest of the API only calls these functions; it never sees SQL.
`%s` placeholders are filled in by psycopg itself, which escapes values safely
(never build SQL with f-strings: that's how SQL injection happens).
"""

from pathlib import Path

from psycopg.rows import class_row
from psycopg_pool import ConnectionPool

from app.models import Check, Monitor, MonitorStatus

SCHEMA_FILE = Path(__file__).with_name("schema.sql")

_pool: ConnectionPool | None = None


def init(database_url: str) -> None:
    """Open the connection pool and make sure the tables exist."""
    global _pool
    # wait() blocks until the first connections are open, or fails after 30s.
    _pool = ConnectionPool(database_url, min_size=1, max_size=5, open=True)
    _pool.wait(timeout=30)
    with _pool.connection() as conn:
        conn.execute(SCHEMA_FILE.read_text())


def close() -> None:
    global _pool
    if _pool is not None:
        _pool.close()
        _pool = None


def _conn():
    if _pool is None:
        raise RuntimeError("store.init() was not called")
    # Leaving the `with` block commits (or rolls back on error) and returns
    # the connection to the pool.
    return _pool.connection()


def list_monitors() -> list[Monitor]:
    with _conn() as conn:
        cur = conn.cursor(row_factory=class_row(Monitor))
        return cur.execute("SELECT id, name, url, created_at FROM monitors ORDER BY id").fetchall()


def get_monitor(monitor_id: int) -> Monitor | None:
    with _conn() as conn:
        cur = conn.cursor(row_factory=class_row(Monitor))
        return cur.execute(
            "SELECT id, name, url, created_at FROM monitors WHERE id = %s", (monitor_id,)
        ).fetchone()


def create_monitor(name: str, url: str) -> Monitor:
    with _conn() as conn:
        cur = conn.cursor(row_factory=class_row(Monitor))
        return cur.execute(
            "INSERT INTO monitors (name, url) VALUES (%s, %s) RETURNING id, name, url, created_at",
            (name, url),
        ).fetchone()


def delete_monitor(monitor_id: int) -> bool:
    with _conn() as conn:
        cur = conn.execute("DELETE FROM monitors WHERE id = %s", (monitor_id,))
        return cur.rowcount == 1


def add_check(
    monitor_id: int, status_code: int | None, response_ms: int | None, is_up: bool, region: str = "local"
) -> Check:
    """Used by tests; the worker (step 6) writes checks with its own copy of this INSERT."""
    with _conn() as conn:
        cur = conn.cursor(row_factory=class_row(Check))
        return cur.execute(
            """INSERT INTO checks (monitor_id, region, status_code, response_ms, is_up)
               VALUES (%s, %s, %s, %s, %s)
               RETURNING id, monitor_id, region, checked_at, status_code, response_ms, is_up""",
            (monitor_id, region, status_code, response_ms, is_up),
        ).fetchone()


def list_checks(monitor_id: int, limit: int) -> list[Check]:
    """Newest first."""
    with _conn() as conn:
        cur = conn.cursor(row_factory=class_row(Check))
        return cur.execute(
            """SELECT id, monitor_id, region, checked_at, status_code, response_ms, is_up
               FROM checks WHERE monitor_id = %s
               ORDER BY checked_at DESC, id DESC LIMIT %s""",
            (monitor_id, limit),
        ).fetchall()


# A region counts as "checking this monitor" if it sent a result this recently.
# Older results (a region switched off, the Compose checker of last week) drop
# out of the per-region list instead of showing a stale UP forever.
REGION_WINDOW = "10 minutes"


def status_summary() -> list[MonitorStatus]:
    """Every monitor plus its latest check (or NULLs if never checked), and the
    latest check from each region that checked it in the last REGION_WINDOW."""
    with _conn() as conn:
        cur = conn.cursor(row_factory=class_row(MonitorStatus))
        # LEFT JOIN LATERAL = "for each monitor, run this subquery";
        # LEFT keeps monitors that have no checks yet.
        # Regions: DISTINCT ON (region) keeps the first row of each region in
        # the ORDER BY, i.e. the newest; json_agg turns those rows into one JSON
        # array per monitor (psycopg gives it to Python as a list of dicts).
        return cur.execute(
            """SELECT m.id, m.name, m.url,
                      c.is_up, c.checked_at AS last_checked_at, c.response_ms,
                      r.regions
               FROM monitors m
               LEFT JOIN LATERAL (
                   SELECT is_up, checked_at, response_ms FROM checks
                   WHERE monitor_id = m.id
                   ORDER BY checked_at DESC, id DESC LIMIT 1
               ) c ON true
               LEFT JOIN LATERAL (
                   SELECT coalesce(json_agg(latest ORDER BY latest.region), '[]') AS regions
                   FROM (
                       SELECT DISTINCT ON (region) region, is_up, checked_at, response_ms
                       FROM checks
                       WHERE monitor_id = m.id AND checked_at > now() - %s::interval
                       ORDER BY region, checked_at DESC, id DESC
                   ) latest
               ) r ON true
               ORDER BY m.id""",
            (REGION_WINDOW,),
        ).fetchall()


def reset() -> None:
    """Delete all data (tests only)."""
    with _conn() as conn:
        conn.execute("TRUNCATE monitors, checks RESTART IDENTITY")
