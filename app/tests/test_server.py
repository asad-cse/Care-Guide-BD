"""Graceful shutdown and the container health check, against a real uvicorn server."""

import os
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

import pytest

from devops_task import healthcheck
from devops_task.config import Config
from devops_task.logging_setup import build_logger
from devops_task.server import build_server


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _status(url: str) -> int | None:
    try:
        with urllib.request.urlopen(url, timeout=1) as resp:
            return resp.status
    except urllib.error.HTTPError as exc:
        return exc.code
    except OSError:
        return None


def _wait_for(predicate, timeout: float = 5.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.02)
    pytest.fail("condition not met in time")


@pytest.fixture
def running_server(logs):
    config = Config(port=_free_port(), drain_delay=0.3, shutdown_timeout=3, log_level="DEBUG")
    server = build_server(config, build_logger(config, logs), host="127.0.0.1")
    # Not the main thread -> uvicorn does not install signal handlers, so the
    # test triggers shutdown by calling handle_exit like the signal would.
    thread = threading.Thread(target=server.run, daemon=True)
    thread.start()
    url = f"http://127.0.0.1:{config.port}"
    _wait_for(lambda: _status(f"{url}/health") == 200)
    yield server, thread, url, config
    server.should_exit = True
    thread.join(timeout=5)


def test_graceful_shutdown_drains_then_stops(running_server, logs):
    server, thread, url, _ = running_server

    server.handle_exit(15, None)  # SIGTERM
    # During the drain delay the server still answers, but reports 503 ...
    _wait_for(lambda: _status(f"{url}/health") == 503)
    # ... then it stops accepting connections and the serve loop ends.
    thread.join(timeout=5)
    assert not thread.is_alive()
    assert _status(f"{url}/health") is None
    assert any(e["msg"] == "shutdown signal received, draining" for e in logs.entries())


def test_healthcheck_command(running_server):
    server, _, _, config = running_server
    assert healthcheck.check(str(config.port)) == 0
    server.state.ready = False
    assert healthcheck.check(str(config.port)) == 1


def test_healthcheck_fails_without_server():
    assert healthcheck.check(str(_free_port())) == 1
    assert healthcheck.check("not-a-port") == 1


def test_process_exits_zero_on_sigterm(tmp_path):
    """End to end: `python -m devops_task` must drain and exit 0 on SIGTERM
    (uvicorn re-raises the signal after shutdown; server.main() handles that)."""
    port = _free_port()
    env = {
        **os.environ,
        "PORT": str(port),
        "SHUTDOWN_DRAIN_DELAY": "200ms",
        "PYTHONPATH": str(Path(__file__).resolve().parents[1]),
    }
    proc = subprocess.Popen(
        [sys.executable, "-m", "devops_task"],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    try:
        _wait_for(lambda: _status(f"http://127.0.0.1:{port}/health") == 200, timeout=10)
        proc.send_signal(signal.SIGTERM)
        out, _ = proc.communicate(timeout=10)
    finally:
        if proc.poll() is None:
            proc.kill()
    assert proc.returncode == 0, out
    assert '"msg":"server stopped gracefully"' in out
