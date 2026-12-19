"""Endpoints that exist only to exercise the proxy layer.

/api/slow triggers gateway timeouts and /api/fail triggers retries and
circuit breakers, on demand.
"""

import asyncio

from fastapi import APIRouter, HTTPException, Query
from fastapi.responses import JSONResponse

from app.config import settings

router = APIRouter()


@router.get("/api/slow")
async def slow(seconds: float = Query(1.0, ge=0)) -> dict:
    """Sleep for the requested number of seconds, then answer."""
    if seconds > settings.slow_max_seconds:
        raise HTTPException(
            status_code=400,
            detail=f"seconds must be at most {settings.slow_max_seconds}.",
        )
    await asyncio.sleep(seconds)
    return {"slept_seconds": seconds, "instance": settings.instance}


@router.get("/api/fail")
async def fail(code: int = Query(500)) -> JSONResponse:
    """Return whatever status code was asked for (400 to 599)."""
    if not 400 <= code <= 599:
        raise HTTPException(status_code=400, detail="code must be between 400 and 599.")
    return JSONResponse(
        {"error": "deliberate failure", "code": code, "instance": settings.instance},
        status_code=code,
    )
