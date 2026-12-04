"""Checker: every N seconds, check every monitor and send the results to the queue.

Run with:  python -m app.checker
Config (environment variables, all required):
  API_URL                 where to fetch the list of monitors
  SQS_QUEUE_URL           where to send results
  CHECK_INTERVAL_SECONDS  time between rounds
  CHECK_TIMEOUT_SECONDS   per-URL timeout
boto3 additionally reads AWS_DEFAULT_REGION, AWS_ENDPOINT_URL_SQS and credentials
from the environment by itself.
"""

import json
import logging
import os
import signal
import sys
import threading
import time
from datetime import datetime, timezone

import boto3
import httpx2

from app.check import check_url

# Logs go to stdout (Python's default would be stderr). Docker collects stdout,
# and later Kubernetes / CloudWatch pick it up from there: no log files.
logging.basicConfig(
    stream=sys.stdout,
    level=logging.INFO,
    format="%(asctime)s %(levelname)s [checker] %(message)s",
)
log = logging.getLogger(__name__)
# httpx2 logs every request at INFO; we already log one line per check ourselves.
logging.getLogger("httpx2").setLevel(logging.WARNING)
logging.getLogger("httpx").setLevel(logging.WARNING)

# Set when Docker/Kubernetes asks us to stop (SIGTERM) or on Ctrl+C (SIGINT).
stop = threading.Event()


def _handle_stop_signal(signum, _frame):
    log.info("Received %s, finishing current round and exiting", signal.Signals(signum).name)
    stop.set()


def fetch_monitors(api_url: str) -> list[dict]:
    response = httpx2.get(f"{api_url}/monitors", timeout=10)
    response.raise_for_status()  # turn 4xx/5xx into an exception
    return response.json()


def run_round(api_url: str, queue_url: str, timeout: float, sqs) -> None:
    try:
        monitors = fetch_monitors(api_url)
    except httpx2.HTTPError as exc:
        # The API being down must not kill the checker: log and try next round.
        log.error("Could not fetch monitors from %s: %s", api_url, exc)
        return

    for monitor in monitors:
        if stop.is_set():
            return
        result = check_url(monitor["url"], timeout=timeout)
        message = {
            "monitor_id": monitor["id"],
            "url": monitor["url"],
            "checked_at": datetime.now(timezone.utc).isoformat(),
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


def main() -> None:
    api_url = os.environ["API_URL"].rstrip("/")
    queue_url = os.environ["SQS_QUEUE_URL"]
    interval = float(os.environ["CHECK_INTERVAL_SECONDS"])
    timeout = float(os.environ["CHECK_TIMEOUT_SECONDS"])

    signal.signal(signal.SIGTERM, _handle_stop_signal)
    signal.signal(signal.SIGINT, _handle_stop_signal)

    sqs = boto3.client("sqs")
    log.info("Starting: every %ss, api=%s, queue=%s", interval, api_url, queue_url)

    while not stop.is_set():
        started = time.monotonic()
        run_round(api_url, queue_url, timeout, sqs)
        # Sleep for the rest of the interval, but wake up at once if asked to stop.
        # (Event.wait is used instead of time.sleep exactly for that.)
        stop.wait(max(0.0, interval - (time.monotonic() - started)))

    log.info("Stopped")


if __name__ == "__main__":
    main()
