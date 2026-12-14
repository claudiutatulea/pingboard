"""Tests for the shared check round and the Lambda handler. No network: the
monitor list, the checks and the queue are all fakes."""

import json

import pytest

from app import checker, lambda_handler


class FakeSqs:
    """Records what would have been sent to the queue."""

    def __init__(self):
        self.sent = []

    def send_message(self, QueueUrl, MessageBody):
        self.sent.append((QueueUrl, json.loads(MessageBody)))


MONITORS = [{"id": 1, "url": "https://a.example"}, {"id": 2, "url": "https://b.example"}]
UP = {"status_code": 200, "response_ms": 5, "is_up": True, "error": None}


@pytest.fixture
def fakes(monkeypatch):
    """Fake API and checks for run_round; returns the fake queue."""
    monkeypatch.setattr(checker, "fetch_monitors", lambda api_url: MONITORS)
    monkeypatch.setattr(checker, "check_url", lambda url, timeout: UP)
    return FakeSqs()


def test_run_round_sends_one_result_per_monitor_with_region(fakes):
    assert checker.run_round("http://api", "q-url", 10, fakes, region="us-east-1") == 2
    assert [m["monitor_id"] for _, m in fakes.sent] == [1, 2]
    assert all(m["region"] == "us-east-1" and m["is_up"] for _, m in fakes.sent)
    assert all(url == "q-url" for url, _ in fakes.sent)


def api_down(api_url):
    raise checker.httpx2.ConnectError("refused")


def test_run_round_returns_none_when_the_api_is_down(monkeypatch):
    monkeypatch.setattr(checker, "fetch_monitors", api_down)
    assert checker.run_round("http://api", "q-url", 10, FakeSqs()) is None


@pytest.fixture
def lambda_env(monkeypatch, fakes):
    """The environment Lambda + Terraform give the function; the fake queue client."""
    monkeypatch.setenv("AWS_REGION", "ap-southeast-1")  # set by Lambda itself
    monkeypatch.setenv("API_URL", "https://pingboard.example/api/")
    monkeypatch.setenv("SQS_QUEUE_URL", "q-url")
    monkeypatch.setenv("CHECK_TIMEOUT_SECONDS", "10")
    monkeypatch.setattr(lambda_handler, "_sqs", fakes)
    return fakes


def test_handler_checks_everything_and_reports_its_region(lambda_env):
    assert lambda_handler.handler({}, None) == {"region": "ap-southeast-1", "checked": 2}
    assert all(m["region"] == "ap-southeast-1" for _, m in lambda_env.sent)


def test_handler_fails_the_invocation_when_the_api_is_down(lambda_env, monkeypatch):
    monkeypatch.setattr(checker, "fetch_monitors", api_down)
    with pytest.raises(RuntimeError, match="monitor list"):
        lambda_handler.handler({}, None)
