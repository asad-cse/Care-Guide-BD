"""FastAPI application: routes plus an ASGI middleware for request IDs,
structured access logs, Prometheus metrics and error recovery."""

from __future__ import annotations

import json
import logging
import secrets
import time
from dataclasses import dataclass
from typing import Any

from fastapi import FastAPI
from fastapi.responses import JSONResponse, Response
from prometheus_client import CONTENT_TYPE_LATEST, generate_latest
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from devops_task._version import __version__
from devops_task.config import Config
from devops_task.metrics import Metrics

# Probe and scrape traffic is high-volume and uninteresting: it is kept out of
# the business metrics (it would dilute the error rate) and logged at debug.
NOISY_ROUTES = frozenset({"/health", "/metrics"})


class AppState:
    """Mutable runtime state shared between the app and the server."""

    def __init__(self) -> None:
        self.ready = True  # set to False on SIGTERM so traffic drains away


def create_app(config: Config, logger: logging.Logger, state: AppState | None = None) -> FastAPI:
    state = state or AppState()
    metrics = Metrics(env=config.env)

    # Interactive docs are disabled: they are not needed by clients and only
    # add attack surface.
    app = FastAPI(
        title="devops-task", version=__version__, docs_url=None, redoc_url=None, openapi_url=None
    )
    app.state.runtime = state
    app.state.metrics = metrics

    @app.get("/")
    def root() -> dict[str, str]:
        return {"message": "Hello from DevOps Task!", "status": "running", "version": __version__}

    @app.get("/health")
    def health() -> JSONResponse:
        if not state.ready:
            return JSONResponse({"status": "shutting_down"}, status_code=503)
        return JSONResponse({"status": "ok"})

    @app.get("/metrics")
    def prometheus_metrics() -> Response:
        return Response(generate_latest(metrics.registry), media_type=CONTENT_TYPE_LATEST)

    if config.enable_error_simulation:
        # Disabled by default; only used to demo the error-rate panels and alerts.
        @app.get("/simulate/error")
        def simulate_error() -> JSONResponse:
            return JSONResponse({"error": "simulated failure"}, status_code=500)

    app.add_middleware(ObservabilityMiddleware, logger=logger, metrics=metrics)
    return app


@dataclass
class _Outcome:
    """What the middleware learned about one request."""

    request_id: str
    start: float
    status: int = 500
    response_bytes: int = 0
    response_started: bool = False
    error: BaseException | None = None


class ObservabilityMiddleware:
    """Pure ASGI middleware (no BaseHTTPMiddleware) so it can read the matched
    route from the scope after routing and see the real status code."""

    def __init__(self, app: ASGIApp, logger: logging.Logger, metrics: Metrics) -> None:
        self.app = app
        self.logger = logger
        self.metrics = metrics

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return

        headers = dict(scope.get("headers") or [])
        request_id = headers.get(b"x-request-id", b"").decode("latin-1")
        if not request_id or len(request_id) > 64:
            request_id = secrets.token_hex(8)
        outcome = _Outcome(request_id=request_id, start=time.perf_counter())

        async def send_wrapper(message: Message) -> None:
            if message["type"] == "http.response.start":
                outcome.response_started = True
                outcome.status = message["status"]
                message["headers"] = [
                    *message.get("headers", []),
                    (b"x-request-id", request_id.encode()),
                ]
            elif message["type"] == "http.response.body":
                outcome.response_bytes += len(message.get("body", b""))
            await send(message)

        self.metrics.in_flight.inc()
        try:
            await self.app(scope, receive, send_wrapper)
        except Exception as exc:  # recover like a panic handler: never crash the worker
            outcome.error = exc
            outcome.status = 500
            if not outcome.response_started:
                body = json.dumps({"error": "internal server error"}).encode()
                await send_wrapper(
                    {
                        "type": "http.response.start",
                        "status": 500,
                        "headers": [(b"content-type", b"application/json")],
                    }
                )
                await send_wrapper({"type": "http.response.body", "body": body})
        finally:
            self.metrics.in_flight.dec()
            self._record(scope, outcome)

    def _record(self, scope: Scope, outcome: _Outcome) -> None:
        elapsed = time.perf_counter() - outcome.start
        status = outcome.status
        method = scope["method"]
        # FastAPI stores the matched route in the scope; its path is the template.
        matched = scope.get("route")
        route = getattr(matched, "path", None) or "unmatched"
        noisy = route in NOISY_ROUTES

        if not noisy:
            code = str(status)
            self.metrics.requests.labels(method=method, path=route, status=code).inc()
            self.metrics.duration.labels(method=method, path=route).observe(elapsed)
            if status >= 500:
                self.metrics.errors.labels(method=method, path=route, status=code).inc()

        if noisy:
            level = logging.DEBUG
        elif status >= 500:
            level = logging.ERROR
        elif status >= 400:
            level = logging.WARNING
        else:
            level = logging.INFO

        client = scope.get("client")
        headers = dict(scope.get("headers") or [])
        fields: dict[str, Any] = {
            "request_id": outcome.request_id,
            "method": method,
            "path": scope.get("path", ""),
            "route": route,
            "status": status,
            "duration_ms": round(elapsed * 1000, 3),
            "bytes": outcome.response_bytes,
            "remote_addr": f"{client[0]}:{client[1]}" if client else "",
            "user_agent": headers.get(b"user-agent", b"").decode("latin-1"),
        }
        if outcome.error is not None:
            self.logger.error(
                "unhandled exception",
                exc_info=outcome.error,
                extra={"fields": {"request_id": outcome.request_id}},
            )
        self.logger.log(level, "request completed", extra={"fields": fields})
