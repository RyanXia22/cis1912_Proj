"""Unit tests for the tiny app.

These run on every pull request in CI (see .github/workflows/ci.yml) and
again before any release ships (see .github/workflows/deploy.yml), so a
release that breaks basic behavior never even reaches the deploy step.
"""

import os
import pathlib
import sys

# Make `import main` resolve to app/main.py when pytest is invoked from the
# repository root (e.g. `pytest app/tests -q`).
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

import pytest

from main import app as flask_app


@pytest.fixture
def client():
    os.environ.pop("FAILURE_MODE", None)
    os.environ.setdefault("APP_VERSION", "test-version")
    flask_app.config["TESTING"] = True
    yield flask_app.test_client()
    os.environ.pop("APP_VERSION", None)


def test_healthz_ok(client):
    resp = client.get("/healthz")
    assert resp.status_code == 200
    assert resp.get_json()["status"] == "ok"


def test_version_ok(client):
    resp = client.get("/version")
    assert resp.status_code == 200
    body = resp.get_json()
    assert body["version"] == "test-version"
    assert body["failure_mode"] == "ok"


def test_index_ok(client):
    resp = client.get("/")
    assert resp.status_code == 200
    assert b"selfhealing" in resp.data


def test_broken_release_fails_health_checks(client):
    """The whole demo in one test: a broken release fails its health checks."""
    os.environ["FAILURE_MODE"] = "broken"
    resp = client.get("/healthz")
    assert resp.status_code == 503  # ALB target group marks the task unhealthy
    assert resp.get_json()["status"] == "broken"


def test_broken_release_returns_500s(client):
    os.environ["FAILURE_MODE"] = "broken"
    assert client.get("/version").status_code == 500
    assert client.get("/").status_code == 500


def test_version_env_respected(client):
    os.environ["APP_VERSION"] = "v42"
    assert client.get("/version").get_json()["version"] == "v42"
