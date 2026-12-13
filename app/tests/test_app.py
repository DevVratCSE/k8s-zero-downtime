"""Endpoint tests using FastAPI's in-process TestClient."""

from __future__ import annotations

import time

import pytest
from fastapi.testclient import TestClient

from release_probe.config import Settings
from release_probe.main import create_app
from release_probe.state import LifecycleState


def make_client(**overrides: object) -> tuple[TestClient, LifecycleState]:
    settings = Settings(app_version="v1.2.3", build_sha="abc1234", hostname="pod-a", **overrides)
    state = LifecycleState(
        startup_delay_seconds=settings.startup_delay_seconds,
        force_unready=settings.force_unready,
    )
    return TestClient(create_app(settings, state)), state


@pytest.fixture
def client() -> TestClient:
    c, _ = make_client()
    return c


def test_healthz_ok(client: TestClient) -> None:
    resp = client.get("/healthz")
    assert resp.status_code == 200
    assert resp.json() == {"status": "ok"}


def test_readyz_ready_by_default(client: TestClient) -> None:
    resp = client.get("/readyz")
    assert resp.status_code == 200
    assert resp.json() == {"status": "ready"}


def test_readyz_flips_when_draining_but_liveness_stays_green() -> None:
    client, state = make_client()
    assert client.get("/readyz").status_code == 200

    assert state.start_draining() is True
    assert state.start_draining() is False  # idempotent

    resp = client.get("/readyz")
    assert resp.status_code == 503
    assert resp.json() == {"status": "draining"}
    # Liveness must not fail during drain, or kubelet would restart the pod.
    assert client.get("/healthz").status_code == 200
    # Work is still served while draining (in-flight + stragglers).
    assert client.get("/work", params={"iterations": 10}).status_code == 200


def test_readyz_respects_startup_delay() -> None:
    client, _ = make_client(startup_delay_seconds=0.3)
    resp = client.get("/readyz")
    assert resp.status_code == 503
    assert resp.json() == {"status": "starting"}
    time.sleep(0.35)
    assert client.get("/readyz").status_code == 200


def test_readyz_force_unready_simulates_broken_release() -> None:
    client, _ = make_client(force_unready=True)
    resp = client.get("/readyz")
    assert resp.status_code == 503
    assert resp.json() == {"status": "forced-unready"}


def test_version_reports_env_values(client: TestClient) -> None:
    resp = client.get("/version")
    assert resp.status_code == 200
    assert resp.json() == {"version": "v1.2.3", "build_sha": "abc1234", "hostname": "pod-a"}


def test_version_from_environment(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("APP_VERSION", "v9.9.9")
    monkeypatch.setenv("BUILD_SHA", "deadbee")
    monkeypatch.setenv("POD_NAME", "pod-env")
    client = TestClient(create_app())
    assert client.get("/version").json() == {
        "version": "v9.9.9",
        "build_sha": "deadbee",
        "hostname": "pod-env",
    }


def test_work_returns_deterministic_digest(client: TestClient) -> None:
    first = client.get("/work", params={"iterations": 500}).json()
    second = client.get("/work", params={"iterations": 500}).json()
    assert first["iterations"] == 500
    assert first["digest"] == second["digest"]
    assert len(first["digest"]) == 16
    assert first["elapsed_ms"] >= 0
    assert first["version"] == "v1.2.3"


@pytest.mark.parametrize("iterations", [0, -1, 200_001])
def test_work_rejects_out_of_range(client: TestClient, iterations: int) -> None:
    assert client.get("/work", params={"iterations": iterations}).status_code == 422


def test_metrics_exposes_request_counters_and_build_info(client: TestClient) -> None:
    client.get("/healthz")
    client.get("/version")
    client.get("/does-not-exist")
    body = client.get("/metrics").text

    assert 'release_probe_build_info{build_sha="abc1234",version="v1.2.3"} 1.0' in body
    assert 'release_probe_http_requests_total{method="GET",path="/healthz",status="200"} 1.0' in body
    assert 'release_probe_http_requests_total{method="GET",path="other",status="404"} 1.0' in body
    assert "release_probe_http_request_duration_seconds_bucket" in body
    assert "release_probe_draining 0.0" in body


def test_metrics_report_draining(client: TestClient) -> None:
    client.app.state.lifecycle.start_draining()
    assert "release_probe_draining 1.0" in client.get("/metrics").text


def test_two_apps_have_isolated_registries() -> None:
    a, _ = make_client()
    b, _ = make_client()
    a.get("/healthz")
    assert 'path="/healthz"' in a.get("/metrics").text
    assert 'path="/healthz"' not in b.get("/metrics").text
