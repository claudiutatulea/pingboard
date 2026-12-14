"""Code shared by the checker and the worker: logging and clean shutdown."""

import logging
import signal
import sys
import threading

# Set when Docker/Kubernetes asks us to stop (SIGTERM) or on Ctrl+C (SIGINT).
stop = threading.Event()


def setup_logging(name: str) -> logging.Logger:
    """Log to stdout. Docker collects stdout, and later Kubernetes/CloudWatch
    pick it up from there: no log files inside containers."""
    logging.basicConfig(
        stream=sys.stdout,  # Python's default would be stderr
        level=logging.INFO,
        format=f"%(asctime)s %(levelname)s [{name}] %(message)s",
    )
    # On AWS Lambda the runtime has already installed its own log handler, so
    # basicConfig above does nothing, and the root level stays at WARNING:
    # our INFO lines (UP/DOWN) would vanish. Set the level explicitly.
    logging.getLogger().setLevel(logging.INFO)
    # Libraries that are chatty at INFO level: keep only their warnings.
    for noisy in ("httpx2", "httpx", "botocore", "boto3", "urllib3"):
        logging.getLogger(noisy).setLevel(logging.WARNING)
    return logging.getLogger(name)


def install_stop_handlers(log: logging.Logger) -> None:
    """A process running as PID 1 in a container ignores SIGTERM unless it
    installs a handler; without this, `docker stop` waits 10s and then kills it."""

    def handler(signum, _frame):
        log.info("Received %s, finishing current work and exiting", signal.Signals(signum).name)
        stop.set()

    signal.signal(signal.SIGTERM, handler)
    signal.signal(signal.SIGINT, handler)
