from fastapi.testclient import TestClient

from main import APP_VERSION, app


@app.get("/_boom")
async def boom():
    raise RuntimeError("test failure")


client = TestClient(app, raise_server_exceptions=False)


def test_root_returns_message_status_and_version():
    response = client.get("/")
    assert response.status_code == 200
    assert response.json() == {
        "message": "Hello from DevOps Task!",
        "status": "running",
        "version": APP_VERSION,
    }


def test_health_is_ok():
    response = client.get("/health")
    assert response.status_code == 200
    assert response.json() == {"status": "ok"}


def test_metrics_expose_count_and_latency_histogram():
    client.get("/")
    body = client.get("/metrics").text
    assert 'http_requests_total{method="GET",path="/",status="200"}' in body
    assert "http_request_duration_seconds_bucket" in body
    assert "http_errors_total" in body or "# HELP http_errors_total" in body


def test_unknown_path_does_not_create_new_label_values():
    client.get("/some-random-scanner-path-123")
    body = client.get("/metrics").text
    assert 'path="unmatched"' in body
    assert "some-random-scanner-path-123" not in body


def test_server_error_is_counted():
    response = client.get("/_boom")
    assert response.status_code == 500
    body = client.get("/metrics").text
    assert 'http_errors_total{method="GET",path="/_boom"}' in body
