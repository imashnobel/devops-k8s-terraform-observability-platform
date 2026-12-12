"""Small web service: / , /health , /metrics.

All configuration comes from environment variables:
  PORT (8080), LOG_LEVEL (INFO), APP_ENV (local), APP_VERSION (from VERSION file / image build arg)
"""

import json
import logging
import os
import sys
import time
from contextlib import asynccontextmanager
from datetime import UTC, datetime

import uvicorn
from fastapi import FastAPI, Request, Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

PORT = int(os.getenv("PORT", "8080"))
LOG_LEVEL = os.getenv("LOG_LEVEL", "INFO").upper()
APP_ENV = os.getenv("APP_ENV", "local")
APP_VERSION = os.getenv("APP_VERSION", "0.0.0-dev")

REQUESTS = Counter("http_requests_total", "Total HTTP requests", ["method", "path", "status"])
ERRORS = Counter("http_errors_total", "Total HTTP responses with 5xx status", ["method", "path"])
LATENCY = Histogram(
    "http_request_duration_seconds",
    "HTTP request latency in seconds",
    ["method", "path"],
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5),
)


class JsonFormatter(logging.Formatter):
    """One JSON object per line on stdout."""

    def format(self, record: logging.LogRecord) -> str:
        entry = {
            "ts": datetime.now(UTC).isoformat(timespec="milliseconds"),
            "level": record.levelname.lower(),
            "msg": record.getMessage(),
            "env": APP_ENV,
        }
        entry.update(getattr(record, "extra_fields", {}))
        if record.exc_info:
            entry["exc"] = self.formatException(record.exc_info)
        return json.dumps(entry)


def setup_logging() -> logging.Logger:
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(JsonFormatter())
    root = logging.getLogger()
    root.handlers = [handler]
    root.setLevel(LOG_LEVEL)
    return logging.getLogger("app")


log = setup_logging()


@asynccontextmanager
async def lifespan(_: FastAPI):
    log.info("service starting", extra={"extra_fields": {"version": APP_VERSION, "port": PORT}})
    yield
    # uvicorn handles SIGTERM: stops accepting, drains in-flight requests, then runs this.
    log.info("service shutting down gracefully")


app = FastAPI(
    title="devops-task",
    version=APP_VERSION,
    lifespan=lifespan,
    docs_url=None,
    redoc_url=None,
    openapi_url=None,
)


def route_template(request: Request) -> str:
    """Use the route template as the metric label to keep cardinality bounded."""
    route = request.scope.get("route")
    return route.path if route else "unmatched"


@app.middleware("http")
async def observe(request: Request, call_next):
    start = time.perf_counter()
    status = 500
    try:
        response = await call_next(request)
        status = response.status_code
        return response
    finally:
        duration = time.perf_counter() - start
        path = route_template(request)
        REQUESTS.labels(request.method, path, str(status)).inc()
        LATENCY.labels(request.method, path).observe(duration)
        if status >= 500:
            ERRORS.labels(request.method, path).inc()
        level = logging.ERROR if status >= 500 else logging.INFO
        log.log(
            level,
            "request",
            extra={
                "extra_fields": {
                    "method": request.method,
                    "path": path,
                    "status": status,
                    "duration_ms": round(duration * 1000, 2),
                }
            },
        )


@app.get("/")
def index():
    return {"message": "Hello from DevOps Task!", "status": "running", "version": APP_VERSION}


@app.get("/health")
def health():
    return {"status": "ok"}


@app.get("/metrics")
def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.get("/boom", include_in_schema=False)
def boom():
    """Deliberate 500 used to demo alerts/dashboards. Disabled unless ENABLE_BOOM=true."""
    if os.getenv("ENABLE_BOOM", "false").lower() != "true":
        return Response(status_code=404)
    raise RuntimeError("deliberate failure for observability demo")


if __name__ == "__main__":
    uvicorn.run(
        app, host="0.0.0.0", port=PORT, log_config=None, access_log=False, timeout_graceful_shutdown=20
    )
