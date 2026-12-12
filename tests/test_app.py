import os

os.environ["APP_VERSION"] = "9.9.9"
os.environ["ENABLE_BOOM"] = "true"

from fastapi.testclient import TestClient  # noqa: E402

from app.main import app  # noqa: E402

client = TestClient(app, raise_server_exceptions=False)


def test_index():
    r = client.get("/")
    assert r.status_code == 200
    assert r.json() == {"message": "Hello from DevOps Task!", "status": "running", "version": "9.9.9"}


def test_health():
    r = client.get("/health")
    assert r.status_code == 200
    assert r.json()["status"] == "ok"


def test_metrics_exposes_required_series():
    client.get("/")
    body = client.get("/metrics").text
    assert "http_requests_total" in body
    assert "http_errors_total" in body
    assert "http_request_duration_seconds_bucket" in body


def test_error_counter_increments_on_500():
    client.get("/boom")
    body = client.get("/metrics").text
    assert 'http_errors_total{method="GET",path="/boom"}' in body


def test_unknown_path_has_bounded_label():
    client.get("/does-not-exist-123")
    assert 'path="unmatched"' in client.get("/metrics").text
