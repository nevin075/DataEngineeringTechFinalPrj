"""Spark cluster health check and a small in-memory job registry.

PySpark is imported only when the first job runs, so the service starts
quickly and the unit tests can run on a machine without Spark installed.
"""

import json
import logging
import threading
import time
import urllib.request
import uuid
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from typing import Optional

from app.config import settings

log = logging.getLogger("data_api.spark")

JOB_TYPES = ("sum_range", "estimate_pi")
MAX_JOB_SIZE = 50_000_000

_jobs: dict[str, dict] = {}
_jobs_lock = threading.Lock()
# One job at a time per instance keeps the shared 2-core worker usable.
_executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="spark-job")
_session = None
_session_lock = threading.Lock()


def _now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def check_spark() -> tuple[bool, str]:
    """Ask the Spark master for its state.

    Healthy means the master reports ALIVE and has at least one worker.
    This does not start a Spark application, so it is cheap enough for
    Envoy to call every few seconds.
    """
    url = settings.spark_master_ui.rstrip("/") + "/json/"
    try:
        with urllib.request.urlopen(url, timeout=2) as response:
            state = json.load(response)
    except Exception as exc:
        return False, f"{type(exc).__name__}: {exc}"
    alive_workers = state.get("aliveworkers", 0)
    if state.get("status") != "ALIVE":
        return False, f"master status is {state.get('status')}"
    if alive_workers < 1:
        return False, "no alive workers"
    return True, f"ok ({alive_workers} worker(s))"


def _get_session():
    """Create the SparkSession once and reuse it for every job."""
    global _session
    with _session_lock:
        if _session is None:
            from pyspark.sql import SparkSession

            builder = (
                SparkSession.builder.master(settings.spark_master)
                .appName(f"data-api-{settings.instance}")
                .config("spark.cores.max", "1")
                .config("spark.executor.memory", "512m")
                .config("spark.driver.bindAddress", "0.0.0.0")
                .config("spark.ui.enabled", "false")
            )
            if settings.spark_driver_host:
                builder = builder.config(
                    "spark.driver.host", settings.spark_driver_host
                )
            _session = builder.getOrCreate()
        return _session


def stop_session() -> None:
    """Stop the SparkSession on shutdown so the cluster frees its core."""
    global _session
    with _session_lock:
        if _session is not None:
            _session.stop()
            _session = None


def _run_job(job_id: str) -> None:
    """Execute one job in the worker thread and record the outcome."""
    with _jobs_lock:
        job = _jobs[job_id]
        job["status"] = "running"
        job["started_at"] = _now()
    started = time.monotonic()
    try:
        spark = _get_session()
        size = job["size"]
        if job["job_type"] == "sum_range":
            result = spark.range(size).selectExpr("sum(id) AS total").first()["total"]
        else:  # estimate_pi
            from pyspark.sql import functions as F

            inside = (
                spark.range(size)
                .select(F.rand(seed=42).alias("x"), F.rand(seed=7).alias("y"))
                .where("x * x + y * y <= 1")
                .count()
            )
            result = round(4.0 * inside / size, 6)
        outcome = {"status": "succeeded", "result": result, "error": None}
    except Exception as exc:
        log.exception("Spark job %s failed", job_id)
        outcome = {"status": "failed", "result": None, "error": str(exc)}
    with _jobs_lock:
        job.update(outcome)
        job["finished_at"] = _now()
        job["duration_seconds"] = round(time.monotonic() - started, 2)


def submit_job(job_type: str, size: int) -> dict:
    """Register a job, queue it, and return its record."""
    job_id = f"{settings.instance}-{uuid.uuid4().hex[:8]}"
    job = {
        "job_id": job_id,
        "job_type": job_type,
        "size": size,
        "status": "queued",
        "instance": settings.instance,
        "submitted_at": _now(),
        "started_at": None,
        "finished_at": None,
        "duration_seconds": None,
        "result": None,
        "error": None,
    }
    with _jobs_lock:
        _jobs[job_id] = job
    _executor.submit(_run_job, job_id)
    return dict(job)


def get_job(job_id: str) -> Optional[dict]:
    """Return a copy of a job's record, or None if this instance never saw it."""
    with _jobs_lock:
        job = _jobs.get(job_id)
        return dict(job) if job else None
