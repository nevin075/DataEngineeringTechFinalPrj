# Envoy API Gateway and Sidecar Project

DATA 430 Project 4. An Envoy API gateway in front of a small FastAPI data
service, with a second Envoy running as a sidecar beside each backend
instance. Every request crosses the gateway and a sidecar before it reaches
application code, and all three proxies expose an admin interface for
watching traffic in real time.

```
client ──► gateway :10000 ──┬──► sidecar1 :15001 ──► Data API 127.0.0.1:8000 ──┐
                            └──► sidecar2 :15002 ──► Data API 127.0.0.1:8001 ──┴──► PostgreSQL + Spark (Project 2)
```

The backend serves the retail warehouse (`retail_dw`) and Spark cluster from
Project 2 through six REST endpoints. The work is in the proxy layer:
routing, timeouts, retries, circuit breaking, rate limiting, load balancing,
health checking and observability, all configured in Envoy, with none of it
in the Python code.

## Documentation

| Document | Contents |
|---|---|
| [docs/PROJECT_REPORT.md](docs/PROJECT_REPORT.md) | The project report: architecture, implementation, results, testing, lessons learned |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | Diagrams, port map, Docker networking, why a sidecar |
| [docs/ENVOY_GATEWAY.md](docs/ENVOY_GATEWAY.md) | Gateway config explained, plus the spec Section 7.3 answers |
| [docs/SIDECAR_AND_OBSERVABILITY.md](docs/SIDECAR_AND_OBSERVABILITY.md) | Sidecar config, the four proofs, admin endpoints, counters, traffic walkthrough |
| [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) | Every problem hit, the response flags seen, and how each was diagnosed |

## Prerequisites

- **Docker Desktop** with Docker Compose.
- **The Project 2 stack, built and running.** This project uses its
  PostgreSQL and Spark, joins its Docker network
  (`data430-project2_default`), and builds the backend on its image
  (`data430-prj2-airflow-spark:latest`), so the backend's PySpark matches the
  cluster exactly.
- **Python 3.9 or later** on the host, only for running the tests.
- **No load-testing tool to install:** `hey` runs from a Docker image
  (`williamyeh/hey`).

## Setup

```powershell
copy .env.example .env
notepad .env
```

Fill in `.env`. The user and password must match Project 2's `.env`:

```
POSTGRES_USER=data430
POSTGRES_PASSWORD=<same as Project 2>
WAREHOUSE_DB=retail_dw
POSTGRES_SCHEMA=public
SPARK_MASTER_URL=spark://spark-master:7077
```

`.env` is in `.gitignore` and never committed.

## Running

The easy way (Windows PowerShell). This starts Project 2's PostgreSQL and
Spark, then this stack, and waits until both instances are healthy:

```powershell
.\scripts\start-all.ps1
# If Project 2 isn't at ..\DETProj2\data430-project2:
.\scripts\start-all.ps1 -Project2Dir "C:\path\to\data430-project2"
```

If Windows blocks the script, run it as
`powershell -ExecutionPolicy Bypass -File .\scripts\start-all.ps1`. macOS and
Linux: `./scripts/start-all.sh`.

Or step by step:

```powershell
# In the Project 2 folder
docker compose up -d postgres spark-master spark-worker

# In this folder
docker compose up -d --build
docker compose ps        # gateway, sidecar1, backend1, sidecar2, backend2
```

Stop with `.\scripts\stop-all.ps1` (add `-Project2` to stop Project 2 too),
or `docker compose down`.

## Verifying

Use `curl.exe`, not `curl`, in Windows PowerShell.

```powershell
# Through both proxies (gateway -> sidecar -> app -> PostgreSQL)
curl.exe -s http://localhost:10000/health
curl.exe -s http://localhost:10000/api/tables

# Through the sidecar only
curl.exe -s http://localhost:15001/health

# The app port is not reachable (prints 000: could not connect)
curl.exe -s -o NUL -w "%{http_code}`n" http://localhost:8000/api/tables

# Gateway's view of both instances (both should say healthy)
curl.exe -s http://localhost:9901/clusters | findstr health_flags

# Load balancing: alternates between instance-1 and instance-2
1..6 | % { curl.exe -s -D - -o NUL http://localhost:10000/api/tables | findstr /i x-backend-instance }

# A retry: x-envoy-attempt-count: 4
curl.exe -s -D - -o NUL "http://localhost:10000/api/fail?code=503" | findstr /i "HTTP attempt"

# A gateway timeout: 504 after 15 s
curl.exe -s -w " %{http_code}`n" "http://localhost:10000/api/slow?seconds=20"

# A query
Invoke-RestMethod -Method Post -Uri http://localhost:10000/api/query -ContentType application/json -Body '{"sql":"SELECT customer_type, count(*) AS n FROM customers GROUP BY customer_type"}'

# The rate limiter: many [429] responses
docker run --rm --network data430-project2_default williamyeh/hey -n 500 -c 50 http://gateway:10000/api/tables

# Access logs from all three proxies
docker compose logs gateway sidecar1 sidecar2
```

## API

All through `http://localhost:10000`:

| Method | Path | Behavior |
|---|---|---|
| GET | `/health` | 200 when PostgreSQL and Spark are both reachable, 503 otherwise |
| GET | `/api/tables` | Tables in the configured schema |
| GET | `/api/tables/{name}/schema` | Column names and types for one table |
| POST | `/api/query` | Runs one read-only `SELECT` (body `{"sql": "..."}`); anything else gets 400 |
| POST | `/api/spark/jobs` | Queues a small PySpark job (body `{"job_type": "sum_range", "size": 1000000}`), returns 202 and a job id |
| GET | `/api/spark/jobs/{id}` | Status and result of a job |
| GET | `/api/slow?seconds=N` | Sleeps N seconds, for demonstrating timeouts |
| GET | `/api/fail?code=C` | Returns status C, for demonstrating retries and circuit breaking |
| GET | `/maintenance` | Bonus: a 503 maintenance page served by Envoy alone |

Every response from the app carries `X-Backend-Instance`.

## Ports

| Port | What | Reachable from |
|---|---|---|
| 10000 | Gateway (clients) | anywhere |
| 9901 / 9902 / 9903 | Admin: gateway / sidecar 1 / sidecar 2 | localhost only |
| 15001 / 15002 | Sidecar 1 / sidecar 2 | localhost and the Docker network |
| 8000 / 8001 | App instances | **nowhere** outside their sidecar (bound to 127.0.0.1, not published) |

## Tests

```powershell
pip install -r tests/requirements.txt
python -m pytest tests -v
```

42 tests: 31 unit tests that run the app in-process with fake dependencies,
and 11 integration tests through the gateway on port 10000, which need the
stack running (they're skipped if it isn't).

## Evidence and load testing

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\capture-evidence.ps1   # ~3 min
powershell -ExecutionPolicy Bypass -File .\load\run-load-test.ps1          # ~2 min
```

`capture-evidence.ps1` runs 13 scenarios (success, retry, timeout, no route,
rate limit, circuit breaker, failover, dead backend and more) and saves the
requests, responses and matching log lines from every proxy under
`evidence/`, along with `/clusters` snapshots, admin pages, Prometheus output
and counters. `run-load-test.ps1` measures latency at four depths and saves
the results under `load/results/`. Both scripts deliberately stop and
restart containers, and leave everything running.

Validate all three Envoy configs:

```powershell
foreach ($f in 'gateway', 'sidecar-1', 'sidecar-2') {
  docker run --rm -v "${PWD}/envoy:/cfg" envoyproxy/envoy:v1.31-latest --mode validate -c "/cfg/$f.yaml"
}
```

## Repository layout

```
service/            FastAPI backend (Data API) and its Dockerfile
  app/              main.py, config.py, db.py, spark.py, routes/
envoy/              gateway.yaml, sidecar-1.yaml, sidecar-2.yaml
scripts/            start/stop (PowerShell and bash), capture-evidence.ps1
tests/              test_endpoints.py (unit), test_through_gateway.py (integration)
load/               run-load-test.ps1 and results/
evidence/           access logs, /clusters captures, admin pages, Prometheus, proofs
docs/               report and supporting documentation
docker-compose.yml  the whole stack
.env.example        environment template, no real values
```

## Security note

Security is deliberately out of scope for this project. There's no TLS, no
authentication, and no mTLS between proxies. The Envoy admin interface has
no authentication either, so every admin port is published on `127.0.0.1`
only and must never be exposed publicly. See
[ARCHITECTURE.md](docs/ARCHITECTURE.md#security-gaps-deliberately-out-of-scope)
for what a real deployment would add.
