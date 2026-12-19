# Envoy API Gateway and Sidecar Project

An Envoy API gateway in front of a small FastAPI data service, with a second
Envoy running as a sidecar beside each backend instance. Every request crosses
the gateway and a sidecar before it reaches application code, and both proxies
expose an admin interface for watching traffic in real time.

The backend exposes the existing PostgreSQL database and Spark cluster through
six REST endpoints. The focus of the project is the proxy layer: routing,
retries, timeouts, circuit breaking, rate limiting, load balancing and
observability.

> This README is a work in progress and will be completed as each layer is
> built.

## Repository layout

```
service/    FastAPI backend (Data API)
envoy/      Gateway and sidecar configuration files
scripts/    Start and stop scripts for the stack
tests/      Unit tests and integration tests through the gateway
load/       Load test script and recorded results
evidence/   Access log excerpts and admin /clusters captures
docs/       Project report and supporting documentation
```

## Prerequisites

- Docker and Docker Compose
- Python 3.10 or later (for running tests locally)
- A load generator: `hey`, `wrk` or Locust

## Setup

```bash
cp .env.example .env
# Fill in the values in .env
```

## Running

The PostgreSQL server and Spark cluster from Project 2 must be running
first, because this stack joins their Docker network
(`data430-project2_default`):

```powershell
# In the Project 2 folder
docker compose up -d postgres spark-master spark-worker

# In this folder
docker compose build
docker compose up -d
docker compose ps
```

## Verifying

```powershell
# Through both proxies (gateway -> sidecar -> app)
curl.exe -s http://localhost:10000/health
curl.exe -s http://localhost:10000/api/tables

# Through the sidecar only
curl.exe -s http://localhost:15001/api/tables

# Gateway's view of its upstreams
curl.exe -s http://localhost:9901/clusters | Select-String health_flags

# Access logs from both proxies
docker compose logs gateway sidecar1
```
