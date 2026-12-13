"""Prometheus metrics. Each app instance owns its registry so tests stay isolated."""

from __future__ import annotations

from dataclasses import dataclass

from prometheus_client import CollectorRegistry, Counter, Gauge, Histogram, Info

# Only these paths become label values; anything else is bucketed as "other"
# so a scanner hitting random URLs cannot blow up label cardinality.
KNOWN_PATHS = frozenset({"/", "/healthz", "/readyz", "/version", "/work", "/metrics"})


def path_label(path: str) -> str:
    return path if path in KNOWN_PATHS else "other"


@dataclass
class Metrics:
    registry: CollectorRegistry
    requests: Counter
    latency: Histogram
    in_flight: Gauge
    draining: Gauge
    info: Info


def build_metrics(version: str, build_sha: str) -> Metrics:
    registry = CollectorRegistry()
    requests = Counter(
        "release_probe_http_requests",
        "HTTP requests handled, by method, path and status code.",
        ["method", "path", "status"],
        registry=registry,
    )
    latency = Histogram(
        "release_probe_http_request_duration_seconds",
        "HTTP request latency in seconds.",
        ["method", "path"],
        buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5),
        registry=registry,
    )
    in_flight = Gauge(
        "release_probe_http_requests_in_flight",
        "Requests currently being processed.",
        registry=registry,
    )
    draining = Gauge(
        "release_probe_draining",
        "1 once the process received SIGTERM and stopped reporting ready.",
        registry=registry,
    )
    info = Info("release_probe_build", "Build information.", registry=registry)
    info.info({"version": version, "build_sha": build_sha})
    return Metrics(registry, requests, latency, in_flight, draining, info)
