"""A deliberately tiny web API for the CIS 1912 final project.

The product itself is intentionally small ("hello world plus a health check")
because the project is about the DevOps around it: containerized deploys,
infrastructure as code, blue/green releases with automatic rollback, and
observability.

Routes:
  /         landing page
  /version  identifies which release is live. This is how the demo proves a
            rollback happened: after a broken release is shipped and rolled
            back, /version still reports the last good release.
  /healthz  used by the ALB target group health checks.

The toggle:
  FAILURE_MODE=broken makes every route return errors (500s, and a 503 from
  /healthz). A release "ships broken" when its task definition carries this
  environment variable. The ALB then marks the new (green) tasks unhealthy,
  CodeDeploy fails the deployment, and the automatic rollback keeps production
  on the last good release.
"""

import os

from flask import Flask, jsonify

APP_NAME = os.environ.get("APP_NAME", "selfhealing")


def _broken() -> bool:
    """Read the toggle per request so tests and compose can flip it live."""
    return os.environ.get("FAILURE_MODE", "ok").strip().lower() == "broken"


def _version() -> str:
    return os.environ.get("APP_VERSION", "dev")


app = Flask(__name__)


@app.get("/")
def index():
    if _broken():
        return jsonify(app=APP_NAME, error="this release is intentionally broken"), 500
    return (
        f"<html><body style='font-family: sans-serif; margin: 3rem'>"
        f"<h1>{APP_NAME}</h1>"
        f"<p>A deliberately tiny app for the CIS 1912 final project: "
        f"self-healing blue/green deployments on ECS.</p>"
        f"<ul>"
        f"<li>version: <code>{_version()}</code></li>"
        f"<li>failure mode: <code>{'broken' if _broken() else 'ok'}</code></li>"
        f"</ul>"
        f"<p>Try <code>/version</code> and <code>/healthz</code>.</p>"
        f"</body></html>"
    ), 200


@app.get("/version")
def version():
    if _broken():
        return jsonify(error="this release is intentionally broken"), 500
    return jsonify(
        app=APP_NAME,
        version=_version(),
        failure_mode="broken" if _broken() else "ok",
    )


@app.get("/healthz")
def healthz():
    if _broken():
        return jsonify(status="broken"), 503
    return jsonify(status="ok"), 200
