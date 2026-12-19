"""Unit tests for the Data API, run against the app in-process.

PostgreSQL and Spark are replaced with fakes, so these tests need neither
Docker nor a database:

    python -m pytest tests/test_endpoints.py -v
"""

import asyncpg
import pytest
from fastapi.testclient import TestClient

from app import db, spark
from app.config import settings
from app.main import app


@pytest.fixture
def client():
    return TestClient(app)


@pytest.fixture
def healthy_deps(monkeypatch):
    """PostgreSQL and Spark both reachable."""

    async def pg_ok():
        return True, "ok"

    monkeypatch.setattr(db, "check_postgres", pg_ok)
    monkeypatch.setattr(spark, "check_spark", lambda: (True, "ok (1 worker(s))"))


# ------------------------------------------------------------------ /health


def test_health_ok_when_both_dependencies_up(client, healthy_deps):
    response = client.get("/health")
    assert response.status_code == 200
    body = response.json()
    assert body["status"] == "healthy"
    assert body["checks"]["postgres"]["ok"] and body["checks"]["spark"]["ok"]


def test_health_503_when_postgres_down(client, monkeypatch):
    async def pg_down():
        return False, "ConnectionRefusedError"

    monkeypatch.setattr(db, "check_postgres", pg_down)
    monkeypatch.setattr(spark, "check_spark", lambda: (True, "ok"))
    response = client.get("/health")
    assert response.status_code == 503
    assert response.json()["checks"]["postgres"]["ok"] is False


def test_health_503_when_spark_down(client, monkeypatch):
    async def pg_ok():
        return True, "ok"

    monkeypatch.setattr(db, "check_postgres", pg_ok)
    monkeypatch.setattr(spark, "check_spark", lambda: (False, "no alive workers"))
    assert client.get("/health").status_code == 503


# ------------------------------------------------------------------ instance header


def test_every_response_has_instance_header(client, healthy_deps):
    for path in ("/health", "/api/fail?code=500", "/api/does-not-exist"):
        response = client.get(path)
        assert response.headers["x-backend-instance"] == settings.instance


# ------------------------------------------------------------------ tables


def test_list_tables(client, monkeypatch):
    async def fake_list(schema):
        return ["customers", "orders"]

    monkeypatch.setattr(db, "list_tables", fake_list)
    response = client.get("/api/tables")
    assert response.status_code == 200
    assert response.json()["tables"] == ["customers", "orders"]
    assert response.json()["count"] == 2


def test_table_schema_found(client, monkeypatch):
    async def fake_columns(schema, table):
        return [{"name": "customer_id", "type": "integer", "nullable": False}]

    monkeypatch.setattr(db, "table_columns", fake_columns)
    response = client.get("/api/tables/customers/schema")
    assert response.status_code == 200
    assert response.json()["columns"][0]["name"] == "customer_id"


def test_table_schema_missing_is_404(client, monkeypatch):
    async def no_columns(schema, table):
        return []

    monkeypatch.setattr(db, "table_columns", no_columns)
    assert client.get("/api/tables/nope/schema").status_code == 404


def test_database_outage_is_503_not_500(client, monkeypatch):
    async def refused(schema):
        raise ConnectionRefusedError("Connection refused")

    monkeypatch.setattr(db, "list_tables", refused)
    response = client.get("/api/tables")
    assert response.status_code == 503


# ------------------------------------------------------------------ query safety


@pytest.mark.parametrize(
    "sql",
    [
        "SELECT * FROM customers",
        "select customer_id from customers where city = 'Set'",
        "SELECT 1;",
        "SELECT last_update FROM t",
    ],
)
def test_validate_select_accepts(sql):
    assert db.validate_select(sql)


@pytest.mark.parametrize(
    "sql",
    [
        "",
        "DELETE FROM orders",
        "DROP TABLE orders",
        "SELECT 1; DROP TABLE orders",
        "SELECT * FROM t -- comment",
        "WITH x AS (DELETE FROM orders RETURNING *) SELECT * FROM x",
        "SELECT pg_sleep(1) FROM t FOR UPDATE",
    ],
)
def test_validate_select_rejects(sql):
    with pytest.raises(db.QueryRejected):
        db.validate_select(sql)


def test_rejected_query_returns_400(client):
    response = client.post("/api/query", json={"sql": "DROP TABLE orders"})
    assert response.status_code == 400


def test_query_returns_rows(client, monkeypatch):
    async def fake_select(sql, limit):
        return ["n"], [{"n": 3}], False

    monkeypatch.setattr(db, "run_select", fake_select)
    response = client.post("/api/query", json={"sql": "SELECT count(*) AS n FROM t"})
    assert response.status_code == 200
    assert response.json()["rows"] == [{"n": 3}]


def test_database_error_in_query_is_400(client, monkeypatch):
    async def bad_column(sql, limit):
        raise asyncpg.exceptions.UndefinedColumnError('column "nope" does not exist')

    monkeypatch.setattr(db, "run_select", bad_column)
    response = client.post("/api/query", json={"sql": "SELECT nope FROM t"})
    assert response.status_code == 400


# ------------------------------------------------------------------ slow / fail


def test_slow_sleeps_and_answers(client):
    response = client.get("/api/slow?seconds=0.1")
    assert response.status_code == 200
    assert response.json()["slept_seconds"] == 0.1


def test_slow_rejects_too_long(client):
    assert client.get("/api/slow?seconds=999").status_code == 400


@pytest.mark.parametrize("code", [500, 503, 404])
def test_fail_returns_requested_code(client, code):
    assert client.get(f"/api/fail?code={code}").status_code == code


def test_fail_rejects_non_error_code(client):
    assert client.get("/api/fail?code=200").status_code == 400


# ------------------------------------------------------------------ spark jobs


def test_job_submit_and_status(client, monkeypatch):
    # Run the job without Spark: record it and mark it finished.
    def fake_submit(fn, job_id):
        with spark._jobs_lock:
            spark._jobs[job_id].update(status="succeeded", result=42)

    monkeypatch.setattr(spark._executor, "submit", fake_submit)
    response = client.post("/api/spark/jobs", json={"job_type": "sum_range", "size": 10})
    assert response.status_code == 202
    job_id = response.json()["job_id"]
    assert job_id.startswith(settings.instance + "-")

    status = client.get(f"/api/spark/jobs/{job_id}")
    assert status.status_code == 200
    assert status.json()["status"] == "succeeded"


def test_unknown_job_is_404(client):
    assert client.get("/api/spark/jobs/instance-1-unknown").status_code == 404


def test_invalid_job_type_is_422(client):
    response = client.post("/api/spark/jobs", json={"job_type": "rm_rf"})
    assert response.status_code == 422
