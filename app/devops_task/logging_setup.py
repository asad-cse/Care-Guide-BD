"""Structured JSON logging to stdout using only the standard library."""

from __future__ import annotations

import json
import logging
import sys
from datetime import UTC, datetime
from typing import IO, Any

from devops_task._version import __version__
from devops_task.config import Config

LOGGER_NAME = "devops_task"


class JsonFormatter(logging.Formatter):
    """One JSON object per line with a few constant fields for easy filtering in Loki."""

    def __init__(self, static_fields: dict[str, str]) -> None:
        super().__init__()
        self._static = static_fields

    def format(self, record: logging.LogRecord) -> str:
        timestamp = datetime.fromtimestamp(record.created, tz=UTC)
        entry: dict[str, Any] = {
            "time": timestamp.isoformat(timespec="microseconds"),
            "level": "warn" if record.levelno == logging.WARNING else record.levelname.lower(),
            "msg": record.getMessage(),
            **self._static,
            "logger": record.name,
        }
        fields = getattr(record, "fields", None)
        if isinstance(fields, dict):
            entry.update(fields)
        if record.exc_info:
            entry["exception"] = self.formatException(record.exc_info)
        return json.dumps(entry, default=str, separators=(",", ":"))


def build_logger(config: Config, stream: IO[str] | None = None) -> logging.Logger:
    """Configure the app logger and route uvicorn's own loggers through the same formatter."""
    handler = logging.StreamHandler(stream or sys.stdout)
    handler.setFormatter(
        JsonFormatter({"service": "devops-task", "env": config.env, "version": __version__})
    )

    logger = logging.getLogger(LOGGER_NAME)
    logger.handlers = [handler]
    logger.setLevel(config.log_level)
    logger.propagate = False

    # uvicorn's startup/shutdown/error messages become JSON too. Its access log
    # is disabled: the app's middleware writes richer access logs.
    for name in ("uvicorn", "uvicorn.error"):
        uv_logger = logging.getLogger(name)
        uv_logger.handlers = [handler]
        uv_logger.setLevel(config.log_level)
        uv_logger.propagate = False
    return logger
