# Architecture

This project puts two layers of Envoy Proxy in front of a small FastAPI data
service. Every client request crosses an **edge gateway** and then a
**sidecar** before it reaches application code. The data comes from the
PostgreSQL warehouse and Spark cluster built in Project 2.

## System diagram

```mermaid
flowchart LR
    client["Client<br/>curl, browser, hey"]

    subgraph p4["Project 4 (docker-compose.yml)"]
        gw["Envoy gateway<br/>:10000<br/>admin :9901"]
        subgraph i1["instance 1 (one network namespace)"]
            sc1["Envoy sidecar 1<br/>:15001<br/>admin :9902"]
            app1["Data API (FastAPI)<br/>127.0.0.1:8000"]
        end
        subgraph i2["instance 2 (one network namespace)"]
            sc2["Envoy sidecar 2<br/>:15002<br/>admin :9903"]
            app2["Data API (FastAPI)<br/>127.0.0.1:8001"]
        end
    end

    subgraph p2["Project 2 (already running)"]
        pg[("PostgreSQL 16<br/>retail_dw")]
        spark["Spark 3.5<br/>master + worker"]
    end

    client -->|HTTP| gw
    gw -->|round robin| sc1
    gw -->|round robin| sc2
    sc1 -->|loopback| app1
    sc2 -->|loopback| app2
    app1 & app2 -->|asyncpg| pg
    app1 & app2 -->|PySpark| spark
```

## Port map

| Component | Port | Reachable from | Purpose |
|---|---|---|---|
| Envoy gateway | 10000 | anywhere (published on all interfaces) | The only port clients use |
| Gateway admin | 9901 | host loopback only (`127.0.0.1:9901`) | Stats, config dump, upstream health |
| Envoy sidecar 1 | 15001 | Docker network; host loopback | Inbound listener for instance 1 |
| Sidecar 1 admin | 9902 | host loopback only | Stats for instance 1 |
| Data API instance 1 | 8000 | **inside instance 1 only** (bound to 127.0.0.1, not published) | Application |
| Envoy sidecar 2 | 15002 | Docker network; host loopback | Inbound listener for instance 2 |
| Sidecar 2 admin | 9903 | host loopback only | Stats for instance 2 |
| Data API instance 2 | 8001 | **inside instance 2 only** | Application |
| PostgreSQL (Project 2) | 5432 | Docker network (host port 5433) | Data warehouse `retail_dw` |
| Spark master (Project 2) | 7077, UI 8080 | Docker network (UI on host 8081) | Cluster manager |

Sidecar ports 15001/15002 are published on the host's loopback so the
"sidecar only" proof in Section 8.3 of the spec can be run with `curl`.
Nothing else on the network can reach them except through Docker.

## Components and responsibilities

| Component | Owns | Does not do |
|---|---|---|
| **Gateway** (`envoy/gateway.yaml`) | Routing by path, per-route timeouts, retries, circuit breaking, rate limiting, round-robin load balancing, active health checks, edge access log, request ids | Touch data; know how many processes an instance runs |
| **Sidecar** (`envoy/sidecar-1.yaml`, `sidecar-2.yaml`) | The only way into its instance; per-instance connection limits, timeouts and health checks; per-instance access log and metrics | Load balancing across instances; rate limiting |
| **Data API** (`service/`) | Six endpoints over PostgreSQL and Spark, plus `/api/slow` and `/api/fail` for testing the proxies; `X-Backend-Instance` header on every response | Retries, timeouts, request logging, metrics: none of that is in the Python code |
| **PostgreSQL / Spark** (Project 2) | Data storage and processing | |

Everyone in the chain owns one concern. The application code has no retry
loop, no timeout handling and no request logging; all of that is a property
of the deployment.

## Request flow

```mermaid
sequenceDiagram
    participant C as Client
    participant G as Gateway :10000
    participant S as Sidecar :15002
    participant A as Data API 127.0.0.1:8001
    participant P as PostgreSQL
    C->>G: POST /api/query
    Note over G: rate limit check, match route /api/,<br/>pick healthy endpoint (round robin)
    G->>S: forward (x-request-id added)
    Note over S: match route /, cluster local_app
    S->>A: forward over loopback
    A->>P: SELECT ... (read-only transaction)
    P-->>A: rows
    A-->>S: 200 JSON + X-Backend-Instance
    Note over S: write access log line, update stats
    S-->>G: 200 JSON
    Note over G: write access log line, update stats
    G-->>C: 200 JSON
```

A real request through this path is followed hop by hop, with its log lines
and timings, in [SIDECAR_AND_OBSERVABILITY.md](SIDECAR_AND_OBSERVABILITY.md#traffic-walkthrough).

## How the Docker networking works

Two choices make the sidecar pattern work in Docker Compose.

**1. The app and its sidecar share one network namespace.** `backend1` runs
with `network_mode: "service:sidecar1"`, so the two containers have the same
network interfaces. `127.0.0.1` in the sidecar is the app's own loopback.
That lets the app bind to `127.0.0.1:8000`, exactly as the spec requires,
while the sidecar can still reach it. Nothing else can: the port is not
published, and loopback is not routable from another container or from the
host.

A side effect: if `sidecar1` restarts, `backend1` loses its network and must
be restarted too (`docker compose restart backend1`).

**2. Every Project 4 service joins Project 2's network.** The Compose file
declares `data430-project2_default` as an external network, so `postgres`
and `spark-master` resolve by name, the same way they do for the Project 2
containers. Nothing from Project 2 is copied or rebuilt.

Because of the shared namespaces, the gateway reaches the sidecars by their
Docker DNS names (`sidecar1:15001`, `sidecar2:15002`) rather than by
`127.0.0.1:15001` as in the spec's sample. The cluster type is `STRICT_DNS`,
so a restarted sidecar's new address is picked up automatically.

## Why a sidecar, and not just a gateway

The gateway could route straight to `127.0.0.1:8000` and the demo would
work. The sidecar earns its place because:

- **The app is unreachable except through it.** It binds to loopback, and
  the sidecar is the only way in (proof 3 in the evidence returns `000`,
  could not connect, for both the LAN address and localhost).
- **Resilience moves out of the code.** Timeouts, connection limits and
  health checking happen in Envoy. The Python service knows nothing about
  them.
- **Every instance reports the same way.** Each sidecar produces identical
  metrics and identically formatted logs, whatever language the app is in.
- **Scaling is mechanical.** Instance 2 is the same image with three
  environment variables changed, plus a sidecar file that differs from
  sidecar 1 only in its ports and name, plus one endpoint in the gateway.

**What it costs:** one more hop, one more process and one more config file
per instance. In the load test the extra hop added about 0.3 ms at the
median and 1.2 ms at the 95th percentile (see
[the report](PROJECT_REPORT.md#4-results-and-validation)). That is the same
trade a service mesh makes at scale: a service mesh is many sidecars
configured consistently, plus a control plane to configure them.

## Technology choices

| Choice | Why |
|---|---|
| Envoy 1.31 (`envoyproxy/envoy:v1.31-latest`) | Meets the 1.28+ requirement; same image for all three proxies |
| Static YAML, one file per proxy role | Required by the spec (no control plane); easy to read and diff |
| FastAPI + uvicorn | Required; async fits the asyncpg pool |
| asyncpg pool (max 10 per instance) | Required; lazily created so the app starts even if PostgreSQL is down, and `/health` reports 503 instead of the app crashing |
| PySpark, image built on Project 2's image | Spark requires the driver and the executors to run the same Python and Spark versions. Building on `data430-prj2-airflow-spark:latest` guarantees the backend matches the cluster exactly |
| Spark health from the master's `/json` page | Cheap enough for Envoy to call every 5 s; starting a Spark application in a health check would tie up cluster cores |
| `spark.cores.max = 1` per instance | Two instances share the 2-core worker without starving each other |
| Docker Compose | Encouraged by the spec; also the bonus item for running the stack with one command |

## Security gaps (deliberately out of scope)

The spec excludes security, and the gaps are worth naming:

- **No TLS.** All traffic is plain HTTP, including between proxies. A real
  gateway would terminate TLS, and the mesh would use mTLS between sidecars.
- **No authentication or authorization.** Anyone who can reach port 10000
  can run any `SELECT`. A real deployment would authenticate callers at the
  gateway (JWT or API keys).
- **The admin interface has no authentication** and can change Envoy's
  state (for example `/healthcheck/fail`, `/quitquitquit`). It must never be
  exposed publicly. Here every admin port is published on `127.0.0.1` only.
- **Query safety is a keyword check** plus a read-only transaction. A real
  service would use a database role with read-only grants and query limits.
