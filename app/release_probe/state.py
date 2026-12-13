"""Process-wide lifecycle state shared by the HTTP handlers and the server."""

from __future__ import annotations

import threading
import time


class LifecycleState:
    """Tracks whether this replica should receive new traffic.

    * ``draining`` flips to True on the first SIGTERM and never flips back.
    * ``in_flight`` counts requests currently being handled, so the shutdown
      log line can say how much work was still running.
    """

    def __init__(self, startup_delay_seconds: float = 0.0, force_unready: bool = False) -> None:
        self._lock = threading.Lock()
        self._draining = False
        self._in_flight = 0
        self._started_at = time.monotonic()
        self._startup_delay = startup_delay_seconds
        self._force_unready = force_unready

    @property
    def draining(self) -> bool:
        with self._lock:
            return self._draining

    @property
    def in_flight(self) -> int:
        with self._lock:
            return self._in_flight

    def start_draining(self) -> bool:
        """Mark the replica as draining. Returns True only on the first call."""
        with self._lock:
            if self._draining:
                return False
            self._draining = True
            return True

    def request_started(self) -> None:
        with self._lock:
            self._in_flight += 1

    def request_finished(self) -> None:
        with self._lock:
            self._in_flight -= 1

    def readiness(self) -> tuple[bool, str]:
        """Return (ready, reason)."""
        if self.draining:
            return False, "draining"
        if self._force_unready:
            return False, "forced-unready"
        if time.monotonic() - self._started_at < self._startup_delay:
            return False, "starting"
        return True, "ready"
