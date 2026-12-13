"""uvicorn server with a drain phase before graceful shutdown.

Shutdown timeline for one pod (defaults from the Helm chart):

    t=0    kubelet runs the preStop hook (sleep 5). Meanwhile the endpoint
           controller removes the pod from the Service, and kube-proxy /
           the ingress controller stop routing to it.
    t=5    kubelet sends SIGTERM. We flip /readyz to 503 (belt and braces:
           covers callers that health-check us directly) and keep serving.
    t=10   drain window over: uvicorn stops accepting connections and waits
           up to GRACEFUL_TIMEOUT_SECONDS for in-flight requests.
    t<=30  terminationGracePeriodSeconds: kubelet sends SIGKILL if still alive.
"""

from __future__ import annotations

import logging
import signal
import threading
from types import FrameType

import uvicorn

from .state import LifecycleState

log = logging.getLogger("release_probe")

_SHUTDOWN_SIGNALS = {signal.SIGTERM, signal.SIGINT}


class DrainingServer(uvicorn.Server):
    """A uvicorn.Server whose first SIGTERM/SIGINT starts a drain, not an exit.

    * 1st signal: mark the replica draining, keep serving for ``drain_seconds``,
      then ask uvicorn to shut down gracefully (finish in-flight requests).
    * 2nd signal: hand over to uvicorn's own handling (SIGINT twice = force).
    """

    def __init__(self, config: uvicorn.Config, state: LifecycleState, drain_seconds: float) -> None:
        super().__init__(config)
        self.lifecycle = state
        self.drain_seconds = max(0.0, drain_seconds)
        self._drain_timer: threading.Timer | None = None

    def handle_exit(self, sig: int, frame: FrameType | None) -> None:
        if sig not in _SHUTDOWN_SIGNALS or not self.lifecycle.start_draining():
            # Unknown signal or a repeated one: default uvicorn behaviour.
            super().handle_exit(sig, frame)
            return

        log.info(
            "received %s: readiness -> 503, draining for %.1fs (in_flight=%d)",
            signal.Signals(sig).name,
            self.drain_seconds,
            self.lifecycle.in_flight,
        )
        self._drain_timer = threading.Timer(self.drain_seconds, self._finish_drain)
        self._drain_timer.daemon = True
        self._drain_timer.start()

    def _finish_drain(self) -> None:
        log.info("drain complete; stopping (in_flight=%d)", self.lifecycle.in_flight)
        # Setting should_exit (rather than calling super().handle_exit) lets
        # uvicorn shut down gracefully and the process exit with status 0.
        self.should_exit = True
