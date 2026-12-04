"""The actual uptime check: one URL in, one result out.

Deliberately knows nothing about queues, loops or databases, so the same
function can run inside the local checker loop now and inside a Lambda in Phase 5.
"""

import time

import httpx2


def check_url(url: str, timeout: float = 10.0, client: httpx2.Client | None = None) -> dict:
    """Request `url` once and report what happened.

    "Up" means we got an HTTP response with status 2xx or 3xx within `timeout`.
    `client` is only passed in by tests (to fake responses); normally it's None.
    """
    own_client = client is None
    if own_client:
        client = httpx2.Client(timeout=timeout, follow_redirects=True)

    start = time.perf_counter()  # a clock meant for measuring durations
    try:
        response = client.get(url)
        elapsed_ms = round((time.perf_counter() - start) * 1000)
        return {
            "status_code": response.status_code,
            "response_ms": elapsed_ms,
            "is_up": 200 <= response.status_code < 400,
            "error": None,
        }
    except httpx2.HTTPError as exc:
        # Timeouts, DNS failures, refused connections, TLS errors...: the site is down.
        return {
            "status_code": None,
            "response_ms": None,
            "is_up": False,
            "error": f"{type(exc).__name__}: {exc}",
        }
    finally:
        if own_client:
            client.close()
