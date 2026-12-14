"""The checker as an AWS Lambda function: one round of checks per invocation.

EventBridge Scheduler invokes it every minute, in each region (Phase 5). It
does exactly what the checker pod does each minute: the same run_round().

Lambda calls handler(event, context). Config (environment variables, set by
Terraform):
  API_URL                where to fetch the list of monitors (the public API)
  SQS_QUEUE_URL          the results queue (in eu-west-1, whatever region we run in)
  SQS_REGION             the queue's region (see _queue_client)
  CHECK_TIMEOUT_SECONDS  per-URL timeout
Set by Lambda itself:
  AWS_REGION             the region this copy runs in: sent with every result
"""

import os

import boto3

from app.checker import log, run_round

# Code outside the handler runs once per "execution environment" (a cold
# start); Lambda then reuses that environment for later invocations (warm
# starts). So the SQS client is created once, on first use, and kept.
_sqs = None


def _queue_client():
    global _sqs
    if _sqs is None:
        # An SQS client talks to the region it was created for. A copy running
        # in us-east-1 would create a us-east-1 client by default, but the queue
        # is in eu-west-1: create it for the queue's region explicitly.
        _sqs = boto3.client("sqs", region_name=os.environ.get("SQS_REGION"))
    return _sqs


def handler(event, context) -> dict:
    region = os.environ["AWS_REGION"]
    checked = run_round(
        api_url=os.environ["API_URL"].rstrip("/"),
        queue_url=os.environ["SQS_QUEUE_URL"],
        timeout=float(os.environ["CHECK_TIMEOUT_SECONDS"]),
        sqs=_queue_client(),
        region=region,
    )
    if checked is None:
        # Fail the invocation (an exception): it then counts as an error in
        # Lambda's metrics, instead of looking like a successful empty round.
        raise RuntimeError("Could not fetch the monitor list; see the log above")
    log.info("Lambda round done in %s: %d monitor(s)", region, checked)
    return {"region": region, "checked": checked}
