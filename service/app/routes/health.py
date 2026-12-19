"""GET /health: the endpoint Envoy's active health checks call."""

import asyncio

from fastapi import APIRouter
from fastapi.responses import JSONResponse

from app import db, spark
from app.config import settings

router = APIRouter()


@router.get("/health")
async def health() -> JSONResponse:
    """Return 200 only when PostgreSQL and Spark are both reachable."""
    (pg_ok, pg_detail), (spark_ok, spark_detail) = await asyncio.gather(
        db.check_postgres(),
        asyncio.to_thread(spark.check_spark),
    )
    healthy = pg_ok and spark_ok
    body = {
        "status": "healthy" if healthy else "unhealthy",
        "instance": settings.instance,
        "checks": {
            "postgres": {"ok": pg_ok, "detail": pg_detail},
            "spark": {"ok": spark_ok, "detail": spark_detail},
        },
    }
    return JSONResponse(body, status_code=200 if healthy else 503)
