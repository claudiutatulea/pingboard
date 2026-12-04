"""Unit tests for check_url. No network: httpx2.MockTransport fakes the responses."""

import httpx2

from app.check import check_url


def fake_client(handler) -> httpx2.Client:
    """A client whose requests are answered by `handler` instead of the network."""
    return httpx2.Client(transport=httpx2.MockTransport(handler))


def test_200_is_up():
    client = fake_client(lambda request: httpx2.Response(200))
    result = check_url("https://example.com", client=client)
    assert result["is_up"] is True
    assert result["status_code"] == 200
    assert result["response_ms"] >= 0
    assert result["error"] is None


def test_500_is_down():
    client = fake_client(lambda request: httpx2.Response(500))
    result = check_url("https://example.com", client=client)
    assert result["is_up"] is False
    assert result["status_code"] == 500


def test_404_is_down():
    client = fake_client(lambda request: httpx2.Response(404))
    assert check_url("https://example.com", client=client)["is_up"] is False


def test_connection_error_is_down():
    def refuse(request):
        raise httpx2.ConnectError("connection refused", request=request)

    result = check_url("https://example.com", client=fake_client(refuse))
    assert result["is_up"] is False
    assert result["status_code"] is None
    assert "ConnectError" in result["error"]


def test_timeout_is_down():
    def slow(request):
        raise httpx2.ReadTimeout("timed out", request=request)

    result = check_url("https://example.com", client=fake_client(slow))
    assert result["is_up"] is False
    assert "ReadTimeout" in result["error"]
