"""Drain / graceful-shutdown behaviour.

Two levels:
  * unit: call DrainingServer.handle_exit directly and watch the state machine;
  * end-to-end: start ``python -m release_probe`` as a real process, send it
    SIGTERM and check it keeps serving (but reports not-ready) during the
    drain window, then exits 0.
"""

from __future__ import annotations

import json
import os
import signal
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

import pytest
import uvicorn

from release_probe.config import Settings
from release_probe.main import create_app
from release_probe.server import DrainingServer
from release_probe.state import LifecycleState

APP_DIR = Path(__file__).resolve().parents[1]


def _server(drain_seconds: float) -> tuple[DrainingServer, LifecycleState]:
    state = LifecycleState()
    app = create_app(Settings(hostname="test"), state)
    return DrainingServer(uvicorn.Config(app), state, drain_seconds), state


def _wait_for(predicate, timeout: float = 5.0, interval: float = 0.02) -> bool:  # type: ignore[no-untyped-def]
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(interval)
    return False


def test_first_sigterm_drains_before_exit() -> None:
    server, state = _server(drain_seconds=0.3)

    server.handle_exit(signal.SIGTERM, None)

    assert state.draining is True
    assert server.should_exit is False, "must keep serving during the drain window"
    assert _wait_for(lambda: server.should_exit, timeout=2.0)


def test_zero_drain_exits_promptly() -> None:
    server, state = _server(drain_seconds=0)
    server.handle_exit(signal.SIGTERM, None)
    assert state.draining is True
    assert _wait_for(lambda: server.should_exit, timeout=1.0)


def test_second_signal_falls_back_to_uvicorn_handling() -> None:
    server, _ = _server(drain_seconds=30)
    server.handle_exit(signal.SIGINT, None)
    assert server.should_exit is False

    server.handle_exit(signal.SIGINT, None)  # impatient operator presses Ctrl-C again
    assert server.should_exit is True


# --------------------------------------------------------------------------- e2e


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _get(url: str) -> tuple[int, dict[str, object]]:
    try:
        with urllib.request.urlopen(url, timeout=1) as resp:
            return resp.status, json.loads(resp.read())
    except urllib.error.HTTPError as err:
        return err.code, json.loads(err.read())


@pytest.mark.skipif(sys.platform == "win32", reason="POSIX signals only")
def test_process_drains_on_sigterm_and_exits_cleanly() -> None:
    port = _free_port()
    base = f"http://127.0.0.1:{port}"
    env = {
        **os.environ,
        "HOST": "127.0.0.1",
        "PORT": str(port),
        "DRAIN_SECONDS": "1.5",
        "APP_VERSION": "e2e",
        "LOG_LEVEL": "warning",
    }
    proc = subprocess.Popen(
        [sys.executable, "-m", "release_probe"],
        cwd=APP_DIR,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    try:

        def ready() -> bool:
            try:
                return _get(f"{base}/readyz")[0] == 200
            except OSError:
                return False

        assert _wait_for(ready, timeout=10), "server never became ready"
        assert _get(f"{base}/version")[1]["version"] == "e2e"

        proc.send_signal(signal.SIGTERM)

        # During the drain window: not ready, but still alive and serving.
        assert _wait_for(lambda: _get(f"{base}/readyz")[0] == 503, timeout=1.0)
        assert _get(f"{base}/readyz")[1] == {"status": "draining"}
        assert _get(f"{base}/healthz")[0] == 200
        assert _get(f"{base}/work?iterations=10")[0] == 200
        assert proc.poll() is None, "process exited before the drain window ended"

        assert proc.wait(timeout=10) == 0
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
