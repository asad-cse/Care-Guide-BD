from __future__ import annotations

import io
import json
from collections.abc import Callable

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from devops_task.app import AppState, create_app
from devops_task.config import Config
from devops_task.logging_setup import build_logger


class LogCapture(io.StringIO):
    def entries(self) -> list[dict]:
        return [json.loads(line) for line in self.getvalue().splitlines() if line.strip()]


@pytest.fixture
def logs() -> LogCapture:
    return LogCapture()


@pytest.fixture
def make_client(logs: LogCapture) -> Callable[..., tuple[TestClient, FastAPI, AppState]]:
    def _make(**overrides: object) -> tuple[TestClient, FastAPI, AppState]:
        config = Config(log_level="DEBUG", env="test", **overrides)  # type: ignore[arg-type]
        state = AppState()
        app = create_app(config, build_logger(config, logs), state)
        return TestClient(app, raise_server_exceptions=False), app, state

    return _make
