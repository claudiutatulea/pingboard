"""Checker: every N seconds, check every monitor and send the results to the queue.

Run with:  python -m app.checker
Config (environment variables, all required):
  API_URL                 where to fetch the list of monitors
  SQS_QUEUE_URL           where to send results
  CHECK_INTERVAL_SECONDS  time between rounds
  CHECK_TIMEOUT_SECONDS   per-URL timeout
Optional:
  CHECK_REGION            where the checks run from, sent with every result
                          (default "local"; the Lambda checkers send their AWS region)
boto3 additionally reads AWS_DEFAULT_REGION, AWS_ENDPOINT_URL_SQS and credentials
from the environment by itself.
"""

import json
import os
import time
from datetime import UTC, datetime

import boto3
import httpx2

from app.check import check_url
from app.common import install_stop_handlers, setup_logging, stop

log = setup_logging("checker")


def fetch_monitors(api_url: str) -> list[dict]:
    response = httpx2.get(f"{api_url}/monitors", timeout=10)
    response.raise_for_status()  # turn 4xx/5xx into an exception
    return response.json()


def run_round(api_url: str, queue_url: str, timeout: float, sqs, region: str = "local") -> int | None:
    """Check every monitor once and send each result to the queue.

    Shared by both checkers: the pod calls it in a loop (main below), the Lambda
    function once per invocation (lambda_handler.py). Returns how many monitors
    were checked, or None if the monitor list couldn't be fetched."""
    try:
        monitors = fetch_monitors(api_url)
    except httpx2.HTTPError as exc:
        # The API being down must not kill the checker: log and try next round.
        log.error("Could not fetch monitors from %s: %s", api_url, exc)
        return None

    for monitor in monitors:
        if stop.is_set():
            return None
        result = check_url(monitor["url"], timeout=timeout)
        message = {
            "monitor_id": monitor["id"],
            "url": monitor["url"],
            "region": region,
            "checked_at": datetime.now(UTC).isoformat(),
            **result,
        }
        sqs.send_message(QueueUrl=queue_url, MessageBody=json.dumps(message))
        log.info(
            "%s %s status=%s %sms%s",
            "UP  " if result["is_up"] else "DOWN",
            monitor["url"],
            result["status_code"],
            result["response_ms"],
            f" error={result['error']}" if result["error"] else "",
        )
    log.info("Round done: %d monitor(s) checked", len(monitors))
    return len(monitors)


def main() -> None:
    api_url = os.environ["API_URL"].rstrip("/")
    queue_url = os.environ["SQS_QUEUE_URL"]
    interval = float(os.environ["CHECK_INTERVAL_SECONDS"])
    timeout = float(os.environ["CHECK_TIMEOUT_SECONDS"])
    region = os.environ.get("CHECK_REGION", "local")

    install_stop_handlers(log)

    sqs = boto3.client("sqs")
    log.info("Starting: every %ss, region=%s, api=%s, queue=%s", interval, region, api_url, queue_url)

    while not stop.is_set():
        started = time.monotonic()
        run_round(api_url, queue_url, timeout, sqs, region)
        # Sleep for the rest of the interval, but wake up at once if asked to stop.
        # (Event.wait is used instead of time.sleep exactly for that.)
        stop.wait(max(0.0, interval - (time.monotonic() - started)))

    log.info("Stopped")


if __name__ == "__main__":
    main()
