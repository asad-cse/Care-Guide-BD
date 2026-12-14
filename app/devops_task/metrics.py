"""Prometheus metrics.

Label cardinality is bounded on purpose: ``path`` is the matched route
template (e.g. ``/health``), never the raw URL, and requests that match no
route are recorded as ``unmatched``. A scanner hitting random URLs therefore
cannot create thousands of time series.
"""

from __future__ import annotations

from prometheus_client import (
    GC_COLLECTOR,
    PLATFORM_COLLECTOR,
    PROCESS_COLLECTOR,
    CollectorRegistry,
    Counter,
    Gauge,
    Histogram,
    disable_created_metrics,
)

from devops_task._version import __version__

# Drop the *_created series: they double the series count and nothing uses them.
disable_created_metrics()

LATENCY_BUCKETS = (0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0)


class Metrics:
    def __init__(self, env: str) -> None:
        # A registry per app instance keeps tests isolated from each other.
        self.registry = CollectorRegistry()
        for collector in (PROCESS_COLLECTOR, PLATFORM_COLLECTOR, GC_COLLECTOR):
            self.registry.register(collector)

        self.requests = Counter(
            "http_requests",
            "Total number of HTTP requests handled, by method, route and status code.",
            ["method", "path", "status"],
            registry=self.registry,
        )
        self.errors = Counter(
            "http_request_errors",
            "Total number of HTTP requests that ended in a server error (5xx).",
            ["method", "path", "status"],
            registry=self.registry,
        )
        self.duration = Histogram(
            "http_request_duration_seconds",
            "HTTP request latency in seconds, by method and route.",
            ["method", "path"],
            buckets=LATENCY_BUCKETS,
            registry=self.registry,
        )
        self.in_flight = Gauge(
            "http_requests_in_flight",
            "Number of HTTP requests currently being served.",
            registry=self.registry,
        )
        build_info = Gauge(
            "app_build_info",
            "Build information about the running application (always 1).",
            ["version", "env"],
            registry=self.registry,
        )
        build_info.labels(version=__version__, env=env).set(1)
