from devops_task import __version__


def test_root_returns_message_status_and_version(make_client):
    client, _, _ = make_client()
    resp = client.get("/")
    assert resp.status_code == 200
    assert resp.headers["content-type"] == "application/json"
    assert resp.json() == {
        "message": "Hello from DevOps Task!",
        "status": "running",
        "version": __version__,
    }
    # Compact JSON: the deploy smoke test greps for "version":"<tag>".
    assert f'"version":"{__version__}"' in resp.text


def test_health_reports_readiness(make_client):
    client, _, state = make_client()
    assert client.get("/health").status_code == 200

    state.ready = False  # what happens on SIGTERM
    resp = client.get("/health")
    assert resp.status_code == 503
    assert resp.json() == {"status": "shutting_down"}


def test_metrics_expose_request_error_and_latency_metrics(make_client):
    client, _, _ = make_client(enable_error_simulation=True)
    client.get("/")
    client.get("/simulate/error")
    client.get("/does-not-exist")

    resp = client.get("/metrics")
    assert resp.status_code == 200
    assert resp.headers["content-type"].startswith("text/plain")
    body = resp.text
    for expected in (
        'http_requests_total{method="GET",path="/",status="200"} 1.0',
        'http_requests_total{method="GET",path="/simulate/error",status="500"} 1.0',
        'http_request_errors_total{method="GET",path="/simulate/error",status="500"} 1.0',
        'http_requests_total{method="GET",path="unmatched",status="404"} 1.0',
        'http_request_duration_seconds_bucket{le="0.005",method="GET",path="/"}',
        'http_request_duration_seconds_count{method="GET",path="/"} 1.0',
        f'app_build_info{{env="test",version="{__version__}"}} 1.0',
        "http_requests_in_flight",
    ):
        assert expected in body, expected
    # Probe and scrape traffic must not pollute the business metrics.
    assert 'path="/metrics"' not in body
    assert 'path="/health"' not in body
    # 404 is a client error, not a server error.
    assert 'http_request_errors_total{method="GET",path="unmatched"' not in body
    # *_created series are disabled.
    assert "_created" not in body


def test_error_simulation_disabled_by_default(make_client):
    client, _, _ = make_client()
    assert client.get("/simulate/error").status_code == 404


def test_method_not_allowed(make_client):
    client, _, _ = make_client()
    assert client.post("/").status_code == 405


def test_structured_json_access_log_and_request_id(make_client, logs):
    client, _, _ = make_client()
    resp = client.get("/", headers={"X-Request-ID": "abc123"})
    assert resp.headers["x-request-id"] == "abc123"

    entry = next(e for e in logs.entries() if e["msg"] == "request completed")
    expected = {
        "level": "info",
        "method": "GET",
        "path": "/",
        "route": "/",
        "status": 200,
        "request_id": "abc123",
        "env": "test",
        "service": "devops-task",
        "version": __version__,
    }
    assert expected.items() <= entry.items()
    assert entry["duration_ms"] >= 0
    assert "time" in entry


def test_generated_request_id_and_log_levels(make_client, logs):
    client, _, _ = make_client()
    resp = client.get("/missing")
    assert len(resp.headers["x-request-id"]) == 16
    client.get("/health")

    levels = {e["route"]: e["level"] for e in logs.entries() if e["msg"] == "request completed"}
    assert levels["unmatched"] == "warn"  # 4xx
    assert levels["/health"] == "debug"  # probes are quiet


def test_unhandled_exception_returns_500_and_is_logged(make_client, logs):
    client, app, _ = make_client()

    @app.get("/boom")
    def boom():
        raise RuntimeError("boom")

    resp = client.get("/boom")
    assert resp.status_code == 500
    assert resp.json() == {"error": "internal server error"}
    assert "x-request-id" in resp.headers

    entries = logs.entries()
    assert any(
        e["msg"] == "unhandled exception" and "RuntimeError" in e["exception"] for e in entries
    )
    assert any(e.get("route") == "/boom" and e["level"] == "error" for e in entries)
    metrics = client.get("/metrics").text
    assert 'http_request_errors_total{method="GET",path="/boom",status="500"} 1.0' in metrics
