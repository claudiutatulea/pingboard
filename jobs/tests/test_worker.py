"""Worker tests against a real Postgres (see conftest.py)."""

import logging

from app.worker import handle_result


def add_monitor(db, name="Example", url="https://example.com") -> int:
    return db.execute(
        "INSERT INTO monitors (name, url) VALUES (%s, %s) RETURNING id", (name, url)
    ).fetchone()[0]


def result(monitor_id, minute, is_up, status_code=200):
    """A message body like the checker sends; `minute` makes distinct timestamps."""
    return {
        "monitor_id": monitor_id,
        "url": "https://example.com",
        "checked_at": f"2026-12-04T10:{minute:02d}:00+00:00",
        "status_code": status_code if is_up else 500,
        "response_ms": 50,
        "is_up": is_up,
        "error": None,
    }


def alerts(caplog):
    return [r.getMessage() for r in caplog.records if r.getMessage().startswith("ALERT")]


def test_result_is_saved(db):
    mid = add_monitor(db)
    assert handle_result(db, result(mid, 0, True)) == "saved"
    assert db.execute("SELECT count(*) FROM checks").fetchone()[0] == 1


def test_up_to_down_logs_alert(db, caplog):
    mid = add_monitor(db)
    handle_result(db, result(mid, 0, True))
    with caplog.at_level(logging.INFO):
        handle_result(db, result(mid, 1, False))
    assert len(alerts(caplog)) == 1
    assert "is DOWN" in alerts(caplog)[0]


def test_staying_down_does_not_alert_again(db, caplog):
    mid = add_monitor(db)
    handle_result(db, result(mid, 0, True))
    handle_result(db, result(mid, 1, False))
    caplog.clear()
    with caplog.at_level(logging.INFO):
        handle_result(db, result(mid, 2, False))
    assert alerts(caplog) == []


def test_first_result_down_is_not_an_alert(db, caplog):
    # Spec: alert on a transition from up to down. No previous state = no transition.
    mid = add_monitor(db)
    with caplog.at_level(logging.INFO):
        handle_result(db, result(mid, 0, False))
    assert alerts(caplog) == []


def test_down_to_up_logs_recovered(db, caplog):
    mid = add_monitor(db)
    handle_result(db, result(mid, 0, False))
    with caplog.at_level(logging.INFO):
        handle_result(db, result(mid, 1, True))
    assert any("RECOVERED" in r.getMessage() for r in caplog.records)


def test_duplicate_delivery_is_ignored(db, caplog):
    # SQS is at-least-once: the same message may arrive twice.
    mid = add_monitor(db)
    handle_result(db, result(mid, 0, True))
    down = result(mid, 1, False)
    assert handle_result(db, down) == "saved"  # this one alerts, correctly
    caplog.clear()
    with caplog.at_level(logging.INFO):
        assert handle_result(db, down) == "duplicate"
    assert alerts(caplog) == []  # no second ALERT
    assert db.execute("SELECT count(*) FROM checks").fetchone()[0] == 2


def test_result_for_deleted_monitor_is_dropped(db):
    assert handle_result(db, result(999, 0, True)) == "unknown_monitor"
    assert db.execute("SELECT count(*) FROM checks").fetchone()[0] == 0
