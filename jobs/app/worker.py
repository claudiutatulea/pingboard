"""Worker: read check results from the queue, save them, alert on up -> down.

Run with:  python -m app.worker
Config (environment variables, all required):
  DATABASE_URL    Postgres connection string
  SQS_QUEUE_URL   queue to read from
(boto3 also reads AWS_DEFAULT_REGION, AWS_ENDPOINT_URL_SQS and credentials.)

Safe to run several copies (`docker compose up --scale worker=3`):
  - SQS hands each message to one worker at a time (visibility timeout).
  - SQS may still deliver a message twice ("at-least-once"); the unique index on
    checks(monitor_id, region, checked_at) turns the second INSERT into a no-op.
  - SELECT ... FOR UPDATE on the monitor row makes workers take turns per
    monitor, so two workers can't both miss (or both fire) an ALERT.
"""

import json
import os

import boto3
import psycopg

from app.common import install_stop_handlers, setup_logging, stop

log = setup_logging("worker")

# How long one receive call waits for messages when the queue is empty
# ("long polling"). Fewer empty calls = less cost on real SQS (max is 20s).
# A stop request is noticed after the current call returns, so Compose gives the
# worker a 15s stop grace period (stop_grace_period) to cover this wait.
WAIT_SECONDS = 10


def handle_result(conn: psycopg.Connection, result: dict) -> str:
    """Save one check result. Returns what happened: "saved", "duplicate" or
    "unknown_monitor". Logs ALERT / RECOVERED on state changes.

    Up/down is judged per monitor AND region: a result is compared with the
    previous result from the same region. A site that's down only from one
    region alerts once for that region, instead of flapping every time results
    from different regions alternate."""
    monitor_id = result["monitor_id"]
    # Results from before Phase 5 have no region: they came from the one checker.
    region = result.get("region", "local")

    # Everything inside this block is one transaction: all of it, or none of it.
    with conn.transaction():
        # Lock this monitor's row until the transaction ends. Another worker
        # handling the same monitor waits here, so results are compared in turn.
        monitor = conn.execute(
            "SELECT name, url FROM monitors WHERE id = %s FOR UPDATE", (monitor_id,)
        ).fetchone()
        if monitor is None:
            log.warning("Monitor %s no longer exists; dropping its result", monitor_id)
            return "unknown_monitor"

        # This region's state just before this result (by time, not by arrival order).
        previous = conn.execute(
            """SELECT is_up FROM checks
               WHERE monitor_id = %s AND region = %s AND checked_at < %s
               ORDER BY checked_at DESC LIMIT 1""",
            (monitor_id, region, result["checked_at"]),
        ).fetchone()

        inserted = conn.execute(
            """INSERT INTO checks (monitor_id, region, checked_at, status_code, response_ms, is_up)
               VALUES (%s, %s, %s, %s, %s, %s)
               ON CONFLICT (monitor_id, region, checked_at) DO NOTHING
               RETURNING id""",
            (
                monitor_id,
                region,
                result["checked_at"],
                result["status_code"],
                result["response_ms"],
                result["is_up"],
            ),
        ).fetchone()
        if inserted is None:
            log.info(
                "Duplicate result for monitor %s from %s at %s; ignored",
                monitor_id,
                region,
                result["checked_at"],
            )
            return "duplicate"

    # Only reached after COMMIT: we never alert about something we didn't save.
    name, url = monitor
    was_up = previous[0] if previous else None
    if was_up is True and not result["is_up"]:
        log.warning(
            "ALERT monitor %s %r (%s) is DOWN from %s: status=%s error=%s",
            monitor_id,
            name,
            url,
            region,
            result["status_code"],
            result.get("error"),
        )
    elif was_up is False and result["is_up"]:
        log.info("RECOVERED monitor %s %r (%s) is UP again from %s", monitor_id, name, url, region)
    return "saved"


def main() -> None:
    database_url = os.environ["DATABASE_URL"]
    queue_url = os.environ["SQS_QUEUE_URL"]
    install_stop_handlers(log)
    sqs = boto3.client("sqs")
    log.info("Starting: queue=%s", queue_url)

    conn = None
    while not stop.is_set():
        try:
            if conn is None or conn.closed:
                # autocommit=True: no implicit transaction; we open explicit
                # ones with conn.transaction() in handle_result.
                conn = psycopg.connect(database_url, autocommit=True)

            response = sqs.receive_message(
                QueueUrl=queue_url, MaxNumberOfMessages=10, WaitTimeSeconds=WAIT_SECONDS
            )
            messages = response.get("Messages", [])
            saved = 0
            for message in messages:
                try:
                    if handle_result(conn, json.loads(message["Body"])) == "saved":
                        saved += 1
                except psycopg.OperationalError:
                    raise  # lost the database: handled below (reconnect)
                except Exception:
                    # Don't delete: the message reappears after the visibility
                    # timeout and is retried; after 5 failures it goes to the DLQ.
                    log.exception("Failed to process message %s; will retry", message["MessageId"])
                    continue
                # Delete only AFTER the result is safely in Postgres.
                sqs.delete_message(QueueUrl=queue_url, ReceiptHandle=message["ReceiptHandle"])
            if messages:
                log.info("Batch done: %d message(s) received, %d saved", len(messages), saved)

        except psycopg.OperationalError as exc:
            log.error("Database problem (%s); reconnecting in 5s", exc)
            if conn is not None:
                conn.close()
            conn = None
            stop.wait(5)
        except Exception:
            # e.g. queue unreachable: log, pause, keep going instead of crashing.
            log.exception("Unexpected error; retrying in 5s")
            stop.wait(5)

    if conn is not None:
        conn.close()
    log.info("Stopped")


if __name__ == "__main__":
    main()
