"""HTTP service: a root message, a health check and Prometheus metrics."""
import json
import logging
import os
import sys
import time
from contextlib import asynccontextmanager
from datetime import datetime, timezone

import uvicorn
from fastapi import FastAPI, Request, Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

# All configuration comes from environment variables.
APP_VERSION = os.getenv("APP_VERSION", "0.1.0")
ENVIRONMENT = os.getenv("ENVIRONMENT", "local")
LOG_LEVEL = os.getenv("LOG_LEVEL", "INFO").upper()
PORT = int(os.getenv("PORT", "8080"))

# Probe and scrape traffic would drown real requests in the logs, so it is
# logged at DEBUG. Errors are still logged at ERROR.
QUIET_PATHS = {"/health", "/metrics"}

REQUEST_COUNT = Counter(
    "http_requests_total", "Total HTTP requests", ["method", "path", "status"]
)
ERROR_COUNT = Counter(
    "http_errors_total", "Total HTTP responses with status 5xx", [
        "method", "path"]
)
REQUEST_LATENCY = Histogram(
    "http_request_duration_seconds", "HTTP request latency in seconds", [
        "method", "path"]
)


class JsonFormatter(logging.Formatter):
    """One JSON object per line, so Loki/Alloy can parse fields."""

    FIELDS = ("method", "path", "status", "duration_ms")

    def format(self, record: logging.LogRecord) -> str:
        entry = {
            "timestamp": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
            "level": record.levelname,
            "message": record.getMessage(),
            "environment": ENVIRONMENT,
        }
        for field in self.FIELDS:
            if hasattr(record, field):
                entry[field] = getattr(record, field)
        if record.exc_info:
            entry["exception"] = self.formatException(record.exc_info)
        return json.dumps(entry)


def configure_logging() -> None:
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(JsonFormatter())
    root = logging.getLogger()
    root.handlers = [handler]
    root.setLevel(LOG_LEVEL)


configure_logging()
logger = logging.getLogger("app")


@asynccontextmanager
async def lifespan(_: FastAPI):
    logger.info("starting version=%s", APP_VERSION)
    yield
    logger.info("shutting down")


app = FastAPI(lifespan=lifespan)


@app.middleware("http")
async def observe(request: Request, call_next):
    start = time.perf_counter()
    status = 500  # stays 500 if the handler raises
    try:
        response = await call_next(request)
        status = response.status_code
        return response
    finally:
        duration = time.perf_counter() - start
        # Use the route template, not the raw URL, so metric label cardinality
        # stays bounded. Unknown URLs (scanners, typos) collapse to "unmatched".
        route = request.scope.get("route")
        path = route.path if route else "unmatched"
        REQUEST_COUNT.labels(request.method, path, str(status)).inc()
        REQUEST_LATENCY.labels(request.method, path).observe(duration)
        if status >= 500:
            ERROR_COUNT.labels(request.method, path).inc()
            level = logging.ERROR
        elif request.url.path in QUIET_PATHS:
            level = logging.DEBUG
        else:
            level = logging.INFO
        logger.log(
            level,
            "request",
            extra={
                "method": request.method,
                "path": request.url.path,
                "status": status,
                "duration_ms": round(duration * 1000, 2),
            },
        )


@app.get("/")
async def root():
    return {"message": "Hello from DevOps Task!", "status": "running", "version": APP_VERSION}


@app.get("/health")
async def health():
    return {"status": "ok"}


@app.get("/metrics")
async def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


if __name__ == "__main__":
    # 0.0.0.0 is intentional: inside a container the app must listen on all
    # interfaces. Exposure is controlled by compose/Kubernetes, not here.
    # log_config=None keeps uvicorn from replacing the JSON logging above.
    # On SIGTERM uvicorn stops accepting connections, finishes in-flight
    # requests (up to the timeout below), runs lifespan shutdown, then exits.
    uvicorn.run(
        app,
        host="0.0.0.0",  # nosec B104
        port=PORT,
        log_config=None,
        access_log=False,
        timeout_graceful_shutdown=10,
    )
