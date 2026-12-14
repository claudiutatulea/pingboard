"""Flood the results queue with fake check results, to watch KEDA scale the workers.

Not run directly: scripts/flood-queue.sh pipes it into the checker pod, which
already has the queue settings and, on EKS, the only IAM role that may send to
the queue. So the test needs no extra permissions anywhere.

The fake results are "up" and dated a year ago, one millisecond apart: each one
is a new row for the worker to save, but the monitor's current status doesn't
change and no ALERT fires.
"""

import argparse
import json
import os
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime, timedelta

import boto3

parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
parser.add_argument("--monitor-id", type=int, required=True, help="an existing monitor's id")
parser.add_argument("--count", type=int, default=20000, help="messages to send (default 20000)")
args = parser.parse_args()

queue_url = os.environ["SQS_QUEUE_URL"]
sqs = boto3.client("sqs")  # boto3 clients are safe to share between threads
start = datetime.now(UTC) - timedelta(days=365)


def send_batch(first: int) -> int:
    """Send messages first..first+9 in one call (SQS allows 10 per batch)."""
    entries = []
    for i in range(first, min(first + 10, args.count)):
        result = {
            "monitor_id": args.monitor_id,
            "checked_at": (start + timedelta(milliseconds=i)).isoformat(),
            "status_code": 200,
            "response_ms": 1,
            "is_up": True,
            "error": None,
        }
        entries.append({"Id": str(i - first), "MessageBody": json.dumps(result)})
    response = sqs.send_message_batch(QueueUrl=queue_url, Entries=entries)
    return len(response.get("Successful", []))


# 16 batches in parallel: fast enough to fill the queue quicker than one worker
# empties it.
with ThreadPoolExecutor(max_workers=16) as pool:
    sent = sum(pool.map(send_batch, range(0, args.count, 10)))
print(f"Sent {sent} of {args.count} messages to {queue_url}")
