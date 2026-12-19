"""PostgreSQL access through an asyncpg connection pool."""

import asyncio
import logging
import re
from typing import Optional

import asyncpg

from app.config import settings

log = logging.getLogger("data_api.db")

_pool: Optional[asyncpg.Pool] = None
_pool_lock = asyncio.Lock()

# Words that must never appear in a query sent to /api/query. The read-only
# transaction below would block writes anyway; this check exists so a bad
# query is rejected with a clear 400 before it reaches the database.
_FORBIDDEN = re.compile(
    r"\b(insert|update|delete|drop|alter|create|truncate|grant|revoke|"
    r"copy|vacuum|call|do|merge|comment|lock|set|reset)\b",
    re.IGNORECASE,
)


# Single-quoted strings and double-quoted identifiers ('it''s', "Order Id").
_QUOTED = re.compile(r"'(?:[^']|'')*'|\"(?:[^\"]|\"\")*\"")


class QueryRejected(ValueError):
    """Raised when a query fails the read-only safety check."""


async def get_pool() -> asyncpg.Pool:
    """Return the shared pool, creating it on first use.

    Creating it lazily means the service still starts (and /health reports
    503) when PostgreSQL is down, instead of crashing at startup.
    """
    global _pool
    if _pool is None:
        async with _pool_lock:
            if _pool is None:
                _pool = await asyncpg.create_pool(
                    dsn=settings.postgres_dsn,
                    min_size=1,
                    max_size=10,
                    command_timeout=10,
                    timeout=5,
                )
    return _pool


async def close_pool() -> None:
    """Close the pool when the service shuts down."""
    global _pool
    if _pool is not None:
        await _pool.close()
        _pool = None


async def check_postgres() -> tuple[bool, str]:
    """Run a real query so a dead database is reported as unhealthy."""
    try:
        pool = await get_pool()
        async with pool.acquire() as conn:
            await conn.fetchval("SELECT 1")
        return True, "ok"
    except Exception as exc:  # any failure means "not reachable"
        return False, f"{type(exc).__name__}: {exc}"


async def list_tables(schema: str) -> list[str]:
    """Return the base tables in one schema, sorted by name."""
    pool = await get_pool()
    rows = await pool.fetch(
        """
        SELECT table_name
        FROM information_schema.tables
        WHERE table_schema = $1 AND table_type = 'BASE TABLE'
        ORDER BY table_name
        """,
        schema,
    )
    return [row["table_name"] for row in rows]


async def table_columns(schema: str, table: str) -> list[dict]:
    """Return column name, type and nullability for one table."""
    pool = await get_pool()
    rows = await pool.fetch(
        """
        SELECT column_name, data_type, is_nullable
        FROM information_schema.columns
        WHERE table_schema = $1 AND table_name = $2
        ORDER BY ordinal_position
        """,
        schema,
        table,
    )
    return [
        {
            "name": row["column_name"],
            "type": row["data_type"],
            "nullable": row["is_nullable"] == "YES",
        }
        for row in rows
    ]


def validate_select(sql: str) -> str:
    """Return the cleaned query, or raise QueryRejected.

    Only a single SELECT statement is allowed. A keyword check is enough for
    this project (spec Section 6); the read-only transaction is a second
    layer of protection.
    """
    cleaned = sql.strip().rstrip(";").strip()
    if not cleaned:
        raise QueryRejected("Query is empty.")
    # Check keywords and semicolons outside quoted text only, so a value
    # such as WHERE city = 'Set' is not mistaken for a SET command.
    unquoted = _QUOTED.sub("''", cleaned)
    if "--" in unquoted or "/*" in unquoted:
        raise QueryRejected("SQL comments are not allowed.")
    if ";" in unquoted:
        raise QueryRejected("Only one statement is allowed.")
    if not re.match(r"select\b", unquoted, re.IGNORECASE):
        raise QueryRejected("Only SELECT queries are allowed.")
    match = _FORBIDDEN.search(unquoted)
    if match:
        raise QueryRejected(f"Keyword not allowed: {match.group(0).upper()}")
    return cleaned


async def run_select(sql: str, limit: int) -> tuple[list[str], list[dict], bool]:
    """Run a validated SELECT in a read-only transaction.

    Returns (column names, rows, truncated). At most ``limit`` rows are
    returned; ``truncated`` is True when the query produced more.
    """
    pool = await get_pool()
    async with pool.acquire() as conn:
        async with conn.transaction(readonly=True):
            stmt = await conn.prepare(sql)
            columns = [attr.name for attr in stmt.get_attributes()]
            records = await stmt.fetch()
    truncated = len(records) > limit
    rows = [dict(record) for record in records[:limit]]
    return columns, rows, truncated
