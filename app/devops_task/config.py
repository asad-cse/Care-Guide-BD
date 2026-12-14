"""Runtime configuration, read only from environment variables (12-factor)."""

from __future__ import annotations

import os
from collections.abc import Mapping
from dataclasses import dataclass

_LOG_LEVELS = {
    "debug": "DEBUG",
    "info": "INFO",
    "warn": "WARNING",
    "warning": "WARNING",
    "error": "ERROR",
}
_TRUE = {"1", "true", "yes", "on"}
_FALSE = {"0", "false", "no", "off"}


class ConfigError(ValueError):
    """Raised when an environment variable has an invalid value."""


@dataclass(frozen=True)
class Config:
    port: int = 8080  # PORT
    log_level: str = "INFO"  # LOG_LEVEL: debug | info | warn | error
    env: str = "development"  # APP_ENV
    shutdown_timeout: float = 15.0  # SHUTDOWN_TIMEOUT (seconds): finish in-flight requests
    drain_delay: float = 0.0  # SHUTDOWN_DRAIN_DELAY (seconds): /health returns 503 before closing
    enable_error_simulation: bool = False  # ENABLE_ERROR_SIMULATION: exposes GET /simulate/error
    api_key: str = ""  # APP_API_KEY: example secret, never logged

    @classmethod
    def from_env(cls, env: Mapping[str, str] | None = None) -> Config:
        env = os.environ if env is None else env

        def get(key: str, default: str) -> str:
            value = env.get(key, "").strip()
            return value or default

        port_raw = get("PORT", "8080")
        if not port_raw.isdigit() or not 1 <= int(port_raw) <= 65535:
            raise ConfigError(f"invalid PORT {port_raw!r}: must be an integer between 1 and 65535")

        level_raw = get("LOG_LEVEL", "info").lower()
        if level_raw not in _LOG_LEVELS:
            raise ConfigError(f"invalid LOG_LEVEL {level_raw!r}: use debug, info, warn or error")

        return cls(
            port=int(port_raw),
            log_level=_LOG_LEVELS[level_raw],
            env=get("APP_ENV", "development"),
            shutdown_timeout=_seconds(get("SHUTDOWN_TIMEOUT", "15s"), "SHUTDOWN_TIMEOUT"),
            drain_delay=_seconds(get("SHUTDOWN_DRAIN_DELAY", "0s"), "SHUTDOWN_DRAIN_DELAY"),
            enable_error_simulation=_boolean(
                get("ENABLE_ERROR_SIMULATION", "false"), "ENABLE_ERROR_SIMULATION"
            ),
            api_key=env.get("APP_API_KEY", ""),
        )


def _seconds(raw: str, name: str) -> float:
    """Parse "15", "15s", "500ms" or "2m" into seconds."""
    value = raw.lower()
    units = (("ms", 0.001), ("s", 1.0), ("m", 60.0))
    factor = 1.0
    for suffix, multiplier in units:
        if value.endswith(suffix):
            value, factor = value[: -len(suffix)], multiplier
            break
    try:
        seconds = float(value) * factor
    except ValueError:
        raise ConfigError(f"invalid {name} {raw!r}: use a duration such as 10s") from None
    if seconds < 0:
        raise ConfigError(f"invalid {name} {raw!r}: must not be negative")
    return seconds


def _boolean(raw: str, name: str) -> bool:
    value = raw.lower()
    if value in _TRUE:
        return True
    if value in _FALSE:
        return False
    raise ConfigError(f"invalid {name} {raw!r}: use true or false")
