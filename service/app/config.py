"""Settings for the Data API, read once from environment variables.

Nothing here has a default that contains a credential. The DSN must come
from the environment (docker-compose.yml builds it from .env).
"""

import os
from dataclasses import dataclass


@dataclass(frozen=True)
class Settings:
    """Runtime configuration for one backend instance."""

    instance: str
    postgres_dsn: str
    postgres_schema: str
    spark_master: str
    spark_master_ui: str
    spark_driver_host: str
    query_row_limit: int
    slow_max_seconds: int


def load_settings() -> Settings:
    """Build Settings from the current environment."""
    return Settings(
        instance=os.getenv("BACKEND_INSTANCE", "instance-unknown"),
        postgres_dsn=os.getenv("POSTGRES_DSN", ""),
        postgres_schema=os.getenv("POSTGRES_SCHEMA", "public"),
        spark_master=os.getenv("SPARK_MASTER_URL", "spark://spark-master:7077"),
        # The master's web UI serves cluster state as JSON at /json.
        spark_master_ui=os.getenv("SPARK_MASTER_UI", "http://spark-master:8080"),
        # Executors connect back to the driver, so they need a hostname
        # they can resolve on the Docker network (the sidecar's name).
        spark_driver_host=os.getenv("SPARK_DRIVER_HOST", ""),
        query_row_limit=int(os.getenv("QUERY_ROW_LIMIT", "1000")),
        slow_max_seconds=int(os.getenv("SLOW_MAX_SECONDS", "60")),
    )


settings = load_settings()
