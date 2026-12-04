import pytest
from fastapi.testclient import TestClient

from app import store
from app.main import app

client = TestClient(app)


@pytest.fixture(autouse=True)
def clean_store():
    """Runs around every test so tests don't see each other's data."""
    store.reset()
    yield
    store.reset()


def create(name="Example", url="https://example.com"):
    return client.post("/monitors", json={"name": name, "url": url})


def test_health():
    r = client.get("/health")
    assert r.status_code == 200
    assert r.json() == {"status": "ok"}


def test_create_and_list_monitors():
    r = create()
    assert r.status_code == 201
    body = r.json()
    assert body["id"] == 1
    assert body["name"] == "Example"

    r = client.get("/monitors")
    assert r.status_code == 200
    assert [m["name"] for m in r.json()] == ["Example"]


def test_invalid_url_is_rejected():
    r = create(url="not-a-url")
    assert r.status_code == 422  # Pydantic validation error


def test_get_missing_monitor_returns_404():
    assert client.get("/monitors/999").status_code == 404


def test_delete_monitor():
    create()
    assert client.delete("/monitors/1").status_code == 204
    assert client.get("/monitors/1").status_code == 404
    assert client.delete("/monitors/1").status_code == 404


def test_checks_history_newest_first():
    create()
    store.add_check(1, status_code=200, response_ms=120, is_up=True)
    store.add_check(1, status_code=500, response_ms=80, is_up=False)

    r = client.get("/monitors/1/checks")
    assert r.status_code == 200
    assert [c["is_up"] for c in r.json()] == [False, True]


def test_status_shows_latest_result():
    create(name="Checked")
    create(name="Never checked", url="https://example.org")
    store.add_check(1, status_code=200, response_ms=95, is_up=True)

    r = client.get("/status")
    assert r.status_code == 200
    by_name = {s["name"]: s for s in r.json()}
    assert by_name["Checked"]["is_up"] is True
    assert by_name["Checked"]["response_ms"] == 95
    assert by_name["Never checked"]["is_up"] is None
