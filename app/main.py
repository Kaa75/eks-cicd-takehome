"""Small HTTP service for the EKS take-home.

Settings come from environment variables, filled by Kubernetes:
  GREETING         from the ConfigMap
  API_KEY          from the Secret (never logged, never returned)
  APP_VERSION      the image tag (git SHA), set by the pipeline
  FORCE_NOT_READY  "true" makes /readyz fail; used only to demo a rollback
"""

import json
import logging
import os
import sys
import time

from fastapi import FastAPI, Request, Response
from fastapi.responses import JSONResponse
from prometheus_client import (
    CONTENT_TYPE_LATEST,
    CollectorRegistry,
    Counter,
    Histogram,
    generate_latest,
)

log = logging.getLogger("app")

# Paths polled by Kubernetes and Prometheus every few seconds: counted in
# metrics, but not logged, so logs only show real traffic.
QUIET_PATHS = {"/healthz", "/readyz", "/metrics"}


class JsonFormatter(logging.Formatter):
    """One JSON object per line: easy to search in any log backend."""

    def format(self, record: logging.LogRecord) -> str:
        entry = {
            "time": self.formatTime(record, "%Y-%m-%dT%H:%M:%S%z"),
            "level": record.levelname,
            "logger": record.name,
            "message": record.getMessage(),
        }
        entry.update(getattr(record, "fields", {}))
        return json.dumps(entry)


def setup_logging() -> None:
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(JsonFormatter())
    logging.basicConfig(level=logging.INFO, handlers=[handler], force=True)


def create_app(env: dict | None = None) -> FastAPI:
    """Build the app from settings. Tests pass their own env dict."""
    env = os.environ if env is None else env
    greeting = env.get("GREETING", "hello")
    version = env.get("APP_VERSION", "dev")
    api_key = env.get("API_KEY", "")
    force_not_ready = env.get("FORCE_NOT_READY", "false").lower() == "true"

    # Own registry per app instance, so tests can build many apps.
    registry = CollectorRegistry()
    requests_total = Counter(
        "http_requests_total",
        "HTTP requests by method, route and status code.",
        ["method", "path", "status"],
        registry=registry,
    )
    duration = Histogram(
        "http_request_duration_seconds",
        "HTTP request duration in seconds.",
        ["method", "path"],
        registry=registry,
    )

    # No /docs or /openapi.json: nothing public that maps the API.
    app = FastAPI(title="take-home", docs_url=None, redoc_url=None, openapi_url=None)

    # Log only whether the secret is present, never its value.
    log.info(
        "starting",
        extra={"fields": {"version": version, "api_key_configured": bool(api_key)}},
    )
    if not api_key:
        log.warning("API_KEY is not set: /readyz will return 503")

    @app.middleware("http")
    async def observe(request: Request, call_next):
        start = time.perf_counter()
        status = 500  # stays 500 if the handler raises
        try:
            response = await call_next(request)
            status = response.status_code
            return response
        finally:
            # Label by route template, not raw URL: unknown URLs all become
            # "unmatched", so a scanner cannot create endless metric series.
            route = request.scope.get("route")
            path = route.path if route else "unmatched"
            elapsed = time.perf_counter() - start
            requests_total.labels(request.method, path, str(status)).inc()
            duration.labels(request.method, path).observe(elapsed)
            if path not in QUIET_PATHS:
                log.info(
                    "request",
                    extra={
                        "fields": {
                            "method": request.method,
                            "path": path,
                            "status": status,
                            "duration_ms": round(elapsed * 1000, 1),
                        }
                    },
                )

    @app.get("/")
    def root():
        return {"message": greeting, "version": version}

    @app.get("/healthz")
    def healthz():
        # Liveness: the process answers. No dependency checks here, or a
        # slow dependency would make Kubernetes restart healthy pods.
        return {"status": "ok"}

    @app.get("/readyz")
    def readyz():
        # Readiness: send traffic only when config is complete.
        if api_key and not force_not_ready:
            return {"status": "ready"}
        return JSONResponse({"status": "not ready"}, status_code=503)

    @app.get("/metrics")
    def metrics():
        return Response(generate_latest(registry), media_type=CONTENT_TYPE_LATEST)

    return app


setup_logging()
app = create_app()
