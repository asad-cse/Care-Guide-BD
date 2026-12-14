import pytest

from devops_task.config import Config, ConfigError


def test_defaults():
    cfg = Config.from_env({})
    assert cfg.port == 8080
    assert cfg.env == "development"
    assert cfg.log_level == "INFO"
    assert cfg.shutdown_timeout == 15
    assert cfg.drain_delay == 0
    assert cfg.enable_error_simulation is False
    assert cfg.api_key == ""


def test_values_from_environment():
    cfg = Config.from_env(
        {
            "PORT": "9090",
            "APP_ENV": "production",
            "LOG_LEVEL": "WARN",
            "SHUTDOWN_TIMEOUT": "30s",
            "SHUTDOWN_DRAIN_DELAY": "500ms",
            "ENABLE_ERROR_SIMULATION": "true",
            "APP_API_KEY": "s3cr3t",
        }
    )
    assert cfg.port == 9090
    assert cfg.env == "production"
    assert cfg.log_level == "WARNING"
    assert cfg.shutdown_timeout == 30
    assert cfg.drain_delay == pytest.approx(0.5)
    assert cfg.enable_error_simulation is True
    assert cfg.api_key == "s3cr3t"


@pytest.mark.parametrize(
    "env",
    [
        {"PORT": "abc"},
        {"PORT": "70000"},
        {"LOG_LEVEL": "verbose"},
        {"SHUTDOWN_TIMEOUT": "ten seconds"},
        {"SHUTDOWN_DRAIN_DELAY": "-1s"},
        {"ENABLE_ERROR_SIMULATION": "maybe"},
    ],
)
def test_invalid_values_are_rejected(env):
    with pytest.raises(ConfigError):
        Config.from_env(env)
