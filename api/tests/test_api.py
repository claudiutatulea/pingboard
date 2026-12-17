"""API tests. The `client` fixture comes from conftest.py (pytest finds it by name)."""

from app import store


def create(client, name="Example", url="https://example.com"):
    return client.post("/monitors", json={"name": name, "url": url})


def test_health(client):
    r = client.get("/health")
    assert r.status_code == 200
    assert r.json() == {"status": "ok"}


def test_create_and_list_monitors(client):
    r = create(client)
    assert r.status_code == 201
    body = r.json()
    assert body["id"] == 1
    assert body["name"] == "Example"

    r = client.get("/monitors")
    assert r.status_code == 200
    assert [m["name"] for m in r.json()] == ["Example"]


def test_invalid_url_is_rejected(client):
    r = create(client, url="not-a-url")
    assert r.status_code == 422  # Pydantic validation error


def test_get_missing_monitor_returns_404(client):
    assert client.get("/monitors/999").status_code == 404


def test_delete_monitor(client):
    create(client)
    assert client.delete("/monitors/1").status_code == 204
    assert client.get("/monitors/1").status_code == 404
    assert client.delete("/monitors/1").status_code == 404


def test_checks_history_newest_first(client):
    create(client)
    store.add_check(1, status_code=200, response_ms=120, is_up=True)
    store.add_check(1, status_code=500, response_ms=80, is_up=False)

    r = client.get("/monitors/1/checks")
    assert r.status_code == 200
    assert [c["is_up"] for c in r.json()] == [False, True]


def test_status_shows_latest_result(client):
    create(client, name="Checked")
    create(client, name="Never checked", url="https://example.org")
    store.add_check(1, status_code=200, response_ms=95, is_up=True)

    r = client.get("/status")
    assert r.status_code == 200
    by_name = {s["name"]: s for s in r.json()}
    assert by_name["Checked"]["is_up"] is True
    assert by_name["Checked"]["response_ms"] == 95
    assert by_name["Never checked"]["is_up"] is None


def test_status_shows_latest_result_per_region(client):
    create(client)
    store.add_check(1, status_code=200, response_ms=40, is_up=True, region="us-east-1")
    store.add_check(1, status_code=None, response_ms=None, is_up=False, region="us-east-1")
    store.add_check(1, status_code=200, response_ms=30, is_up=True, region="eu-west-1")
    # A region that last reported an hour ago isn't checking it any more.
    with store._conn() as conn:
        conn.execute(
            "INSERT INTO checks (monitor_id, region, checked_at, status_code, response_ms, is_up)"
            " VALUES (1, 'ap-southeast-1', now() - interval '1 hour', 200, 300, true)"
        )

    [status] = client.get("/status").json()
    regions = [(r["region"], r["is_up"]) for r in status["regions"]]
    assert regions == [("eu-west-1", True), ("us-east-1", False)]  # newest per region, by name


def test_status_regions_empty_when_never_checked(client):
    create(client)
    [status] = client.get("/status").json()
    assert status["regions"] == []


def test_checks_include_region(client):
    create(client)
    store.add_check(1, status_code=200, response_ms=40, is_up=True, region="us-east-1")
    store.add_check(1, status_code=200, response_ms=30, is_up=True)

    assert [c["region"] for c in client.get("/monitors/1/checks").json()] == ["local", "us-east-1"]


def scrape(client) -> dict:
    """GET /metrics, parsed like Prometheus does: {(name, labels): value}."""
    from prometheus_client.parser import text_string_to_metric_families

    r = client.get("/metrics")
    assert r.status_code == 200
    assert r.headers["content-type"].startswith("text/plain")
    return {
        (s.name, tuple(sorted(s.labels.items()))): s.value
        for family in text_string_to_metric_families(r.text)
        for s in family.samples
    }


def test_metrics_per_monitor_and_region(client):
    create(client, name="Example")
    store.add_check(1, status_code=200, response_ms=250, is_up=True, region="eu-west-1")
    store.add_check(1, status_code=None, response_ms=None, is_up=False, region="us-east-1")

    m = scrape(client)
    eu = (("monitor", "Example"), ("monitor_id", "1"), ("region", "eu-west-1"))
    us = (("monitor", "Example"), ("monitor_id", "1"), ("region", "us-east-1"))
    assert m[("pingboard_monitors", ())] == 1
    assert m[("pingboard_monitor_up", eu)] == 1
    assert m[("pingboard_monitor_up", us)] == 0
    assert m[("pingboard_monitor_response_seconds", eu)] == 0.25
    assert ("pingboard_monitor_response_seconds", us) not in m  # no response, no number
    assert m[("pingboard_monitor_last_check_timestamp_seconds", eu)] > 1.7e9  # a Unix time


def test_metrics_without_checks(client):
    create(client)
    m = scrape(client)
    assert m[("pingboard_monitors", ())] == 1
    assert not any(name == "pingboard_monitor_up" for name, _ in m)
