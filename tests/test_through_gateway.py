"""Integration tests that run through the real gateway on port 10000.

The full stack must be running (docker compose up -d, both instances
healthy). The module is skipped if the gateway can't be reached.

    python -m pytest tests/test_through_gateway.py -v
"""

import os
import time
from concurrent.futures import ThreadPoolExecutor

import httpx
import pytest

GATEWAY = os.getenv("GATEWAY_URL", "http://localhost:10000")


def _gateway_up() -> bool:
    try:
        httpx.get(f"{GATEWAY}/health", timeout=3)
        return True
    except httpx.HTTPError:
        return False


pytestmark = pytest.mark.skipif(not _gateway_up(), reason=f"gateway not reachable at {GATEWAY}")


@pytest.fixture(scope="module")
def http():
    with httpx.Client(base_url=GATEWAY, timeout=30) as client:
        yield client


def test_health_through_both_proxies(http):
    response = http.get("/health")
    assert response.status_code == 200
    assert response.json()["status"] == "healthy"
    # Set by the app, so the request really reached a backend instance.
    assert response.headers["x-backend-instance"].startswith("instance-")
    # Set by Envoy, so the request really went through a proxy.
    assert "x-envoy-upstream-service-time" in response.headers


def test_tables_lists_project2_tables(http):
    response = http.get("/api/tables")
    assert response.status_code == 200
    assert {"customers", "orders", "products"} <= set(response.json()["tables"])


def test_query_through_gateway(http):
    response = http.post("/api/query", json={"sql": "SELECT count(*) AS n FROM customers"})
    assert response.status_code == 200
    assert response.json()["rows"][0]["n"] > 0


def test_round_robin_reaches_both_instances(http):
    seen = {http.get("/api/tables").headers["x-backend-instance"] for _ in range(10)}
    assert seen == {"instance-1", "instance-2"}


def test_5xx_is_retried_three_times(http):
    response = http.get("/api/fail?code=503")
    assert response.status_code == 503
    assert response.headers["x-envoy-attempt-count"] == "4"


def test_rejected_query_is_not_retried(http):
    response = http.post("/api/query", json={"sql": "DROP TABLE orders"})
    assert response.status_code == 400
    assert response.headers["x-envoy-attempt-count"] == "1"


def test_unknown_path_is_answered_by_envoy(http):
    response = http.get("/no-such-path")
    assert response.status_code == 404
    # No backend header: Envoy answered (flag NR) without calling a backend.
    assert "x-backend-instance" not in response.headers


def test_maintenance_route_needs_no_backend(http):
    response = http.get("/maintenance")
    assert response.status_code == 503
    assert response.json()["status"] == "maintenance"
    assert "x-backend-instance" not in response.headers


def test_job_status_is_routed_to_owning_instance(http):
    job_ids = [
        http.post("/api/spark/jobs", json={"job_type": "sum_range", "size": 1000}).json()["job_id"]
        for _ in range(4)
    ]
    # Round robin spreads the jobs, but every lookup must find its job.
    for job_id in job_ids:
        response = http.get(f"/api/spark/jobs/{job_id}")
        assert response.status_code == 200, job_id
        assert response.headers["x-backend-instance"] == job_id.rsplit("-", 1)[0]


def test_slow_request_hits_gateway_timeout(http):
    started = time.monotonic()
    response = http.get("/api/slow?seconds=20")
    elapsed = time.monotonic() - started
    assert response.status_code == 504
    assert 14 <= elapsed <= 17  # route timeout is 15s


def test_rate_limiter_returns_429(http):
    # Reused connections, so the burst comfortably exceeds 100 requests/s.
    limits = httpx.Limits(max_connections=50, max_keepalive_connections=50)
    with httpx.Client(base_url=GATEWAY, timeout=10, limits=limits) as burst:
        with ThreadPoolExecutor(max_workers=50) as pool:
            responses = list(pool.map(lambda _: burst.get("/api/tables"), range(400)))
    limited = [r for r in responses if r.status_code == 429]
    assert limited, "expected some 429s from the local rate limiter"
    assert all(r.headers.get("x-local-rate-limit") == "true" for r in limited)
    time.sleep(1.5)  # let the token bucket refill for anything that runs next
