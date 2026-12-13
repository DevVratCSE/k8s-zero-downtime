"""Entrypoint: ``python -m release_probe``."""

from __future__ import annotations

import logging

import uvicorn

from .config import Settings
from .main import create_app
from .server import DrainingServer
from .state import LifecycleState


def main() -> None:
    settings = Settings.from_env()
    logging.basicConfig(
        level=settings.log_level.upper(),
        format="%(asctime)s %(levelname)s %(name)s %(message)s",
    )
    state = LifecycleState(
        startup_delay_seconds=settings.startup_delay_seconds,
        force_unready=settings.force_unready,
    )
    app = create_app(settings, state)
    config = uvicorn.Config(
        app,
        host=settings.host,
        port=settings.port,
        log_level=settings.log_level,
        access_log=settings.access_log,
        timeout_graceful_shutdown=int(settings.graceful_timeout_seconds),
        # Keep-alive shorter than typical proxy idle timeouts, so the proxy
        # never reuses a connection the app has just closed.
        timeout_keep_alive=5,
        proxy_headers=True,
    )
    DrainingServer(config, state, settings.drain_seconds).run()


if __name__ == "__main__":
    main()
