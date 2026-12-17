"""Prometheus metrics for GET /metrics, computed from Postgres at scrape time.

Prometheus *scrapes*: every so often it fetches /metrics, a plain-text page of
`name{label="value"} number` lines, and stores each line as a time series.

Why computed from the database, not counted in memory: on EKS there are
several API pods behind the load balancer, and Prometheus (on its own box,
outside the cluster) reaches whichever one the load balancer picks. Numbers
counted inside one pod would jump around between scrapes; numbers read from
Postgres are the same whichever pod answers.

For the same reason this uses its own registry instead of the client's default
one, which would add per-process metrics (memory, CPU) of a random pod.
"""

from prometheus_client import CollectorRegistry
from prometheus_client.core import GaugeMetricFamily

from app import store

LABELS = ["monitor_id", "monitor", "region"]


class PingboardCollector:
    """Called by the registry on every scrape; yields the current values."""

    def collect(self):
        statuses = store.status_summary()  # the same data as /status

        monitors = GaugeMetricFamily("pingboard_monitors", "Number of monitors registered.")
        monitors.add_metric([], len(statuses))

        # One series per monitor and region that checked it recently (the
        # /status window): a region that stops reporting disappears from here.
        up = GaugeMetricFamily(
            "pingboard_monitor_up",
            "1 if the latest check from this region found the monitor up, 0 if down.",
            labels=LABELS,
        )
        # Prometheus convention: base units (seconds, not milliseconds).
        response = GaugeMetricFamily(
            "pingboard_monitor_response_seconds",
            "Response time of the latest check from this region.",
            labels=LABELS,
        )
        # Convention: export *when* (a Unix timestamp), let queries compute the
        # age: time() - pingboard_monitor_last_check_timestamp_seconds.
        last_check = GaugeMetricFamily(
            "pingboard_monitor_last_check_timestamp_seconds",
            "When this region last checked the monitor (Unix time).",
            labels=LABELS,
        )

        for m in statuses:
            for r in m.regions:
                labels = [str(m.id), m.name, r.region]
                up.add_metric(labels, 1 if r.is_up else 0)
                if r.response_ms is not None:  # no response: no number to report
                    response.add_metric(labels, r.response_ms / 1000)
                last_check.add_metric(labels, r.checked_at.timestamp())

        yield from (monitors, up, response, last_check)


# No describe() on the collector: the registry then doesn't call collect() at
# registration (which would query the database before it's connected).
registry = CollectorRegistry()
registry.register(PingboardCollector())
