"""Runtime configuration, read once from environment variables."""

from __future__ import annotations

import os
import socket
from dataclasses import dataclass


def _env_bool(name: str, default: bool = False) -> bool:
    raw = os.getenv(name)
    if raw is None:
        return default
    return raw.strip().lower() in {"1", "true", "yes", "on"}


def _env_float(name: str, default: float) -> float:
    raw = os.getenv(name)
    if raw is None or raw.strip() == "":
        return default
    return float(raw)


@dataclass(frozen=True)
class Settings:
    """All knobs the service understands.

    The defaults are tuned for Kubernetes: the readiness probe is expected to
    run every ~2s, so a drain window of 5s lets the endpoint controller and
    kube-proxy / the ingress controller notice the pod is going away before
    the HTTP server stops accepting connections.
    """

    app_version: str = "dev"
    build_sha: str = "unknown"
    host: str = "0.0.0.0"  # noqa: S104 - binding all interfaces is intended inside a container
    port: int = 8080
    # Seconds to keep serving (while reporting not-ready) after SIGTERM.
    drain_seconds: float = 5.0
    # Max seconds uvicorn waits for in-flight requests once it stops accepting.
    graceful_timeout_seconds: float = 20.0
    # Simulate a slow start: /readyz returns 503 for this long after boot.
    startup_delay_seconds: float = 0.0
    # Simulate a broken release: /readyz never becomes ready.
    force_unready: bool = False
    log_level: str = "info"
    access_log: bool = False
    hostname: str = "unknown"

    @classmethod
    def from_env(cls) -> Settings:
        return cls(
            app_version=os.getenv("APP_VERSION", "dev"),
            build_sha=os.getenv("BUILD_SHA", "unknown"),
            host=os.getenv("HOST", "0.0.0.0"),  # noqa: S104
            port=int(os.getenv("PORT", "8080")),
            drain_seconds=_env_float("DRAIN_SECONDS", 5.0),
            graceful_timeout_seconds=_env_float("GRACEFUL_TIMEOUT_SECONDS", 20.0),
            startup_delay_seconds=_env_float("STARTUP_DELAY_SECONDS", 0.0),
            force_unready=_env_bool("FORCE_UNREADY"),
            log_level=os.getenv("LOG_LEVEL", "info").lower(),
            access_log=_env_bool("ACCESS_LOG"),
            hostname=os.getenv("POD_NAME") or socket.gethostname(),
        )
