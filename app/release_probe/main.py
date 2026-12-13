"""FastAPI application: health, readiness, version, synthetic work and metrics."""

from __future__ import annotations

import hashlib
import logging
import time
from collections.abc import AsyncIterator, Awaitable, Callable
from contextlib import asynccontextmanager

from fastapi import FastAPI, Query, Request, Response
from fastapi.responses import JSONResponse
from prometheus_client import CONTENT_TYPE_LATEST, generate_latest

from .config import Settings
from .metrics import build_metrics, path_label
from .state import LifecycleState

log = logging.getLogger("release_probe")


def create_app(settings: Settings | None = None, state: LifecycleState | None = None) -> FastAPI:
    settings = settings or Settings.from_env()
    state = state or LifecycleState(
        startup_delay_seconds=settings.startup_delay_seconds,
        force_unready=settings.force_unready,
    )
    metrics = build_metrics(settings.app_version, settings.build_sha)

    @asynccontextmanager
    async def lifespan(_: FastAPI) -> AsyncIterator[None]:
        log.info(
            "starting version=%s sha=%s host=%s",
            settings.app_version,
            settings.build_sha,
            settings.hostname,
        )
        yield
        log.info("stopped; in_flight=%d", state.in_flight)

    app = FastAPI(
        title="release-probe",
        version=settings.app_version,
        lifespan=lifespan,
        docs_url=None,
        redoc_url=None,
    )
    app.state.settings = settings
    app.state.lifecycle = state
    app.state.metrics = metrics

    @app.middleware("http")
    async def observe(request: Request, call_next: Callable[[Request], Awaitable[Response]]) -> Response:
        path = path_label(request.url.path)
        method = request.method
        state.request_started()
        metrics.in_flight.inc()
        start = time.perf_counter()
        status = 500
        try:
            response = await call_next(request)
            status = response.status_code
            return response
        finally:
            metrics.latency.labels(method, path).observe(time.perf_counter() - start)
            metrics.requests.labels(method, path, str(status)).inc()
            metrics.in_flight.dec()
            state.request_finished()

    @app.get("/")
    def index() -> dict[str, str]:
        return {"service": "release-probe", "version": settings.app_version}

    @app.get("/healthz")
    def healthz() -> dict[str, str]:
        # Liveness: "is the process able to serve at all?" It stays green while
        # draining; restarting a pod that is shutting down on purpose is pointless.
        return {"status": "ok"}

    @app.get("/readyz")
    def readyz() -> JSONResponse:
        # Readiness: "should the Service send me new requests?"
        ready, reason = state.readiness()
        metrics.draining.set(1 if state.draining else 0)
        return JSONResponse({"status": reason}, status_code=200 if ready else 503)

    @app.get("/version")
    def version() -> dict[str, str]:
        return {
            "version": settings.app_version,
            "build_sha": settings.build_sha,
            "hostname": settings.hostname,
        }

    @app.get("/work")
    def work(iterations: int = Query(default=2000, ge=1, le=200_000)) -> dict[str, object]:
        # Declared sync on purpose: FastAPI runs it in the threadpool, so the
        # event loop keeps answering probes while load tests hammer this route.
        start = time.perf_counter()
        digest = hashlib.sha256(settings.hostname.encode()).digest()
        for _ in range(iterations):
            digest = hashlib.sha256(digest).digest()
        return {
            "iterations": iterations,
            "digest": digest.hex()[:16],
            "elapsed_ms": round((time.perf_counter() - start) * 1000, 3),
            "version": settings.app_version,
        }

    @app.get("/metrics")
    def prometheus_metrics() -> Response:
        metrics.draining.set(1 if state.draining else 0)
        return Response(generate_latest(metrics.registry), media_type=CONTENT_TYPE_LATEST)

    return app
