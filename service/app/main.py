"""FastAPI entry point for the Data API.

Run with:  uvicorn app.main:app --host 127.0.0.1 --port 8000
Binding to 127.0.0.1 is deliberate: only the sidecar can reach the app.
"""

import logging
from contextlib import asynccontextmanager

import asyncpg
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse

from app import db, spark
from app.config import settings
from app.routes import health, query, spark_jobs, tables, testing

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(name)s: %(message)s",
)
log = logging.getLogger("data_api")


@asynccontextmanager
async def lifespan(app: FastAPI):
    """Close the database pool and Spark session on shutdown."""
    log.info("Starting %s", settings.instance)
    yield
    await db.close_pool()
    spark.stop_session()
    log.info("Stopped %s", settings.instance)


app = FastAPI(title="Data API", version="1.0.0", lifespan=lifespan)


@app.middleware("http")
async def add_instance_header(request: Request, call_next):
    """Tag every response with the instance that served it.

    Without this header there is no way to see load balancing at work.
    """
    response = await call_next(request)
    response.headers["X-Backend-Instance"] = settings.instance
    return response


@app.exception_handler(OSError)
@app.exception_handler(asyncpg.exceptions.InterfaceError)
@app.exception_handler(asyncpg.exceptions.CannotConnectNowError)
async def database_unavailable(request: Request, exc: Exception) -> JSONResponse:
    """Report a lost database connection as 503, which Envoy may retry."""
    log.warning("Database unavailable: %s", exc)
    return JSONResponse(
        {"detail": "Database unavailable.", "instance": settings.instance},
        status_code=503,
        headers={"X-Backend-Instance": settings.instance},
    )


app.include_router(health.router)
app.include_router(tables.router)
app.include_router(query.router)
app.include_router(spark_jobs.router)
app.include_router(testing.router)
