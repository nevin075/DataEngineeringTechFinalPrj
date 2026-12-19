"""POST /api/query: run a read-only SQL query."""

import asyncpg
from fastapi import APIRouter, HTTPException
from fastapi.encoders import jsonable_encoder
from pydantic import BaseModel, Field

from app import db
from app.config import settings

router = APIRouter()


class QueryRequest(BaseModel):
    """Request body for /api/query."""

    sql: str = Field(..., examples=["SELECT * FROM customers LIMIT 5"])


@router.post("/api/query")
async def run_query(request: QueryRequest) -> dict:
    """Run one SELECT and return the rows as JSON.

    Rejected or invalid queries return 400. They are client errors, and a
    5xx would make the gateway retry a request that can never succeed.
    """
    try:
        sql = db.validate_select(request.sql)
    except db.QueryRejected as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc

    try:
        columns, rows, truncated = await db.run_select(sql, settings.query_row_limit)
    except asyncpg.PostgresError as exc:
        # Bad column name, syntax error, permission denied, and so on.
        raise HTTPException(status_code=400, detail=f"Query failed: {exc}") from exc

    return jsonable_encoder(
        {
            "columns": columns,
            "row_count": len(rows),
            "truncated": truncated,
            "row_limit": settings.query_row_limit,
            "rows": rows,
        }
    )
