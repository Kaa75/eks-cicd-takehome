from fastapi.testclient import TestClient

from main import create_app

SECRET = "s3cr3t-test-value-123"
ENV = {"GREETING": "hi from test", "APP_VERSION": "abc123", "API_KEY": SECRET}


def client(env: dict = ENV) -> TestClient:
    return TestClient(create_app(env))


def test_root_returns_message_and_version():
    response = client().get("/")
    assert response.status_code == 200
    assert response.json() == {"message": "hi from test", "version": "abc123"}


def test_healthz_ok():
    assert client().get("/healthz").status_code == 200


def test_readyz_ok_when_secret_present():
    assert client().get("/readyz").status_code == 200


def test_readyz_fails_without_secret():
    env = {**ENV, "API_KEY": ""}
    assert client(env).get("/readyz").status_code == 503


def test_readyz_fails_when_forced():
    env = {**ENV, "FORCE_NOT_READY": "true"}
    assert client(env).get("/readyz").status_code == 503


def test_metrics_counts_requests_by_route():
    c = client()
    c.get("/")
    c.get("/no-such-page")
    body = c.get("/metrics").text
    assert 'http_requests_total{method="GET",path="/",status="200"} 1.0' in body
    # Unknown URLs share one label value, so metric series stay bounded.
    assert 'path="unmatched",status="404"' in body
    assert "no-such-page" not in body


def test_secret_never_in_logs_or_responses(caplog):
    caplog.set_level("DEBUG")
    c = client()
    responses = [c.get(path) for path in ("/", "/healthz", "/readyz", "/metrics", "/x")]

    assert caplog.records, "expected the app to log something"
    for record in caplog.records:
        assert SECRET not in record.getMessage()
        assert SECRET not in str(getattr(record, "fields", ""))
    for response in responses:
        assert SECRET not in response.text
