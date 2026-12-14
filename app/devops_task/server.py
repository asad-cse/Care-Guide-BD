"""Runs the app with uvicorn and implements graceful shutdown:

1. on SIGTERM/SIGINT /health starts returning 503 so load balancers and
   Kubernetes stop sending traffic,
2. after SHUTDOWN_DRAIN_DELAY uvicorn stops accepting connections,
3. in-flight requests get up to SHUTDOWN_TIMEOUT to finish, then the process
   exits with code 0.
"""

from __future__ import annotations

import logging
import signal
import sys
import threading
from types import FrameType

import uvicorn

from devops_task.app import AppState, create_app
from devops_task.config import Config, ConfigError
from devops_task.logging_setup import build_logger


class DrainingServer(uvicorn.Server):
    """uvicorn server that drains before it stops accepting connections."""

    def __init__(
        self, config: uvicorn.Config, state: AppState, drain_delay: float, logger: logging.Logger
    ) -> None:
        super().__init__(config)
        self.state = state
        self.drain_delay = drain_delay
        self.logger = logger
        self._draining = False

    def handle_exit(self, sig: int, frame: FrameType | None) -> None:
        if self._draining:  # second signal: stop waiting, shut down now
            super().handle_exit(sig, frame)
            return
        self._draining = True
        self.state.ready = False
        self.logger.info(
            "shutdown signal received, draining",
            extra={"fields": {"signal": int(sig), "drain_delay_s": self.drain_delay}},
        )
        timer = threading.Timer(self.drain_delay, super().handle_exit, args=(sig, frame))
        timer.daemon = True
        timer.start()


def build_server(config: Config, logger: logging.Logger, host: str = "0.0.0.0") -> DrainingServer:  # noqa: S104 - must listen on all interfaces inside a container
    state = AppState()
    app = create_app(config, logger, state)
    uv_config = uvicorn.Config(
        app,
        host=host,
        port=config.port,
        log_config=None,  # logging is configured by build_logger (JSON)
        access_log=False,  # the middleware writes structured access logs
        server_header=False,
        timeout_graceful_shutdown=int(config.shutdown_timeout) or None,
        lifespan="off",
    )
    return DrainingServer(uv_config, state, config.drain_delay, logger)


def main() -> int:
    try:
        config = Config.from_env()
    except ConfigError as exc:
        sys.stderr.write(f'{{"level":"error","msg":"invalid configuration","error":"{exc}"}}\n')
        return 1

    logger = build_logger(config)
    logger.info(
        "server starting",
        extra={
            "fields": {
                "port": config.port,
                "log_level": config.log_level.lower(),
                "error_simulation": config.enable_error_simulation,
                "api_key_configured": bool(config.api_key),
            }
        },
    )
    # After a graceful shutdown uvicorn re-raises the captured signal so the
    # *previous* handler runs; with Python's defaults that would kill the
    # process (exit 143) or raise KeyboardInterrupt. Handlers that simply
    # return let a graceful shutdown end with exit code 0.
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: None)

    server = build_server(config, logger)
    server.run()
    logger.info("server stopped gracefully")
    return 0
