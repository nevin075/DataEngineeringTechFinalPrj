"""Spark job submission and status endpoints."""

from typing import Literal

from fastapi import APIRouter, HTTPException
from pydantic import BaseModel, Field

from app import spark

router = APIRouter(prefix="/api/spark/jobs")


class JobRequest(BaseModel):
    """Request body for submitting a job."""

    job_type: Literal["sum_range", "estimate_pi"] = "sum_range"
    size: int = Field(1_000_000, ge=1, le=spark.MAX_JOB_SIZE)


@router.post("", status_code=202)
async def submit(request: JobRequest) -> dict:
    """Queue a small PySpark job and return its id straight away."""
    return spark.submit_job(request.job_type, request.size)


@router.get("/{job_id}")
async def status(job_id: str) -> dict:
    """Return a job's status. Jobs live in this instance's memory only."""
    job = spark.get_job(job_id)
    if job is None:
        raise HTTPException(status_code=404, detail=f"Job '{job_id}' not found.")
    return job
