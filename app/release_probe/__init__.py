"""release-probe: a tiny service for observing rollouts and rollbacks."""

from .main import create_app

__all__ = ["create_app"]
