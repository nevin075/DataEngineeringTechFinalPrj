"""Table listing and schema endpoints."""

from fastapi import APIRouter, HTTPException

from app import db
from app.config import settings

router = APIRouter(prefix="/api/tables")


@router.get("")
async def get_tables() -> dict:
    """List the tables in the configured schema."""
    tables = await db.list_tables(settings.postgres_schema)
    return {"schema": settings.postgres_schema, "count": len(tables), "tables": tables}


@router.get("/{name}/schema")
async def get_table_schema(name: str) -> dict:
    """Return column names and types for one table, or 404 if it doesn't exist."""
    columns = await db.table_columns(settings.postgres_schema, name)
    if not columns:
        raise HTTPException(
            status_code=404,
            detail=f"Table '{name}' not found in schema '{settings.postgres_schema}'.",
        )
    return {"schema": settings.postgres_schema, "table": name, "columns": columns}
