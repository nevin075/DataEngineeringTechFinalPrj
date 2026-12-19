# Sidecar and Observability

This document covers the second Envoy layer, the sidecar that sits in front
of each Data API instance, and how both proxies make traffic visible:
admin pages, counters, access logs and Prometheus metrics. It ends with a
walkthrough of one real request from `curl` to PostgreSQL and back.

## What the sidecar adds

Each backend instance has its own Envoy sidecar. The sidecar is the only
way into the instance: the app binds to `127.0.0.1`, and only the sidecar
shares its network namespace.

| Without a sidecar (gateway → app) | With a sidecar (gateway → sidecar → app) |
|---|---|
| The app port must be reachable from the gateway, so it's reachable from the network | The app binds to loopback; the sidecar is the only way in |
| Connection limits and timeouts for an instance live in the app, or nowhere | They live in the sidecar's `local_app` cluster |
| Per-instance metrics depend on what the app's code exports | Every instance exports identical Envoy metrics |
| Per-request logs are whatever the app prints | Every instance writes the same JSON log format |

The Python service has no retry loop, no timeout handling and no request
logging. None of it is needed: it's all in the proxies.

**Cost:** one more hop, one more process and one more config file per
instance. The load test measured the hop at about 0.3 ms median and 1.2 ms
at the 95th percentile (see [Latency with and without the sidecar](#latency-with-and-without-the-sidecar)).

## Sidecar configuration

[`envoy/sidecar-1.yaml`](../envoy/sidecar-1.yaml), explained:

| Block | Setting | Why |
|---|---|---|
| `admin` | `0.0.0.0:9902` inside the container | Published to the host on `127.0.0.1:9902` only |
| `node.id` | `sidecar-instance-1` | Identifies this proxy in `/server_info` and `/config_dump` |
| Listener | `inbound_listener` on `0.0.0.0:15001` | Where the gateway sends traffic |
| Access log | JSON to stdout, with `request_id` and `upstream_service_time_ms` | The request id matches the gateway's line; upstream service time is how long the app itself took |
| Access log filter | skip `user-agent: Envoy/HC` | The gateway's health checks pass through the sidecar every 5 s; without the filter they bury the real requests |
| Route `/api/spark/jobs` | 120 s | Matches the gateway, so the sidecar never cuts a Spark request off early |
| Route `/` | 30 s | Longer than the gateway's 15 s, so the edge decides when to give up |
| Cluster `local_app` | `STATIC`, `127.0.0.1:8000` | The app, over the shared loopback |
| Circuit breakers | 50 / 25 / 100 | Protects one instance (the gateway's limits protect the pair) |
| Health check | `/health` every 5 s, `no_traffic_interval: 5s` | The sidecar's own view of its app |

### The two sidecar files differ only where they must

`sidecar-2.yaml` was generated from `sidecar-1.yaml`. Apart from comments,
the only differences are these five values:

```
admin port        9902                -> 9903
node id           sidecar-instance-1  -> sidecar-instance-2
listener port     15001               -> 15002
log field         sidecar: instance-1 -> sidecar: instance-2
app port          8000                -> 8001
```

Check it yourself with `git diff --no-index envoy/sidecar-1.yaml envoy/sidecar-2.yaml`.

## Proving the sidecar is in the path (spec Section 8.3)

All four proofs were run by `scripts/capture-evidence.ps1`; the results are
in [evidence/sidecar-proofs.txt](../evidence/sidecar-proofs.txt).

| # | Test | Result |
|---|---|---|
| 1 | `curl http://localhost:10000/api/tables` (both proxies) | `200 OK`, `x-backend-instance: instance-2`, `x-envoy-attempt-count: 1` |
| 2 | `curl http://localhost:15001/api/tables` (sidecar only) | `200 OK`, `x-backend-instance: instance-1` |
| 3 | `curl http://172.21.160.1:8000/api/tables` (LAN address) and `http://localhost:8000/api/tables` | HTTP code `000` both times: could not connect |
| 4 | Stop both apps, leave the sidecars running | Gateway `503` with flag `UH` in 0 ms; `/clusters` showed `/failed_active_hc` for instance 1 after 1.6 s and instance 2 after 2.1 s; both back to `healthy` after 10.7 s and 6.9 s once restarted |

Proof 4's three `/clusters` snapshots are in
[evidence/clusters-output](../evidence/clusters-output). The gateway log
line for the dead-backend request:

```json
{"proxy":"gateway","path":"/api/tables","response_code":503,"response_flags":"UH","attempts":0,
 "upstream_host":null,"duration_ms":0,"request_id":"evidence-dead-backend"}
```

Calling the sidecar directly at the same moment shows the layer below:

```json
{"sidecar":"instance-1","path":"/api/tables","response_code":503,"response_flags":"UF",
 "upstream_host":"127.0.0.1:8000","duration_ms":0,"request_id":"evidence-dead-sidecar-only"}
```

The sidecar tried to connect to the app and was refused (`UF`). The gateway
didn't try at all: health checks had already told it there was no healthy
instance (`UH`).

Why the instances went unhealthy so quickly: when the app stops, the
sidecar answers the gateway's health check with a 503, and Envoy marks a
host unhealthy **immediately** on a 503, without waiting for
`unhealthy_threshold`.

A second way to lose an instance came up during testing. Stopping the
**sidecar** container (not the app) made instance 2 disappear from
`/clusters` entirely instead of showing `failed_active_hc`. Docker removed
the `sidecar2` DNS name, and the gateway's `STRICT_DNS` cluster dropped the
host on its next lookup. Either way no traffic went to it.

## Admin interface (spec Section 9.1)

The admin interface has **no authentication** and can change Envoy's state
(`/healthcheck/fail`, `/logging`, `/quitquitquit`). It must never be exposed
publicly. Here every admin port is published on the host's `127.0.0.1` only.

The captures for all three proxies are in [evidence/admin](../evidence/admin).

### `/server_info`: version, uptime and state

| Proxy | Version | State | Uptime | Node id |
|---|---|---|---|---|
| gateway | 1.31.10 | LIVE | 2,649 s | (none set) |
| sidecar1 | 1.31.10 | LIVE | 3,672 s | `sidecar-instance-1` |
| sidecar2 | 1.31.10 | LIVE | 2,052 s | `sidecar-instance-2` |

`LIVE` means the server finished starting and is serving. The uptimes
differ because the proxies were restarted at different points in the
project (the gateway when commit 5 changed its config, sidecar2 during the
failover tests). Every restart resets the counters, which matters when
comparing stats below.

### `/listeners`: what is bound, and where

```
gateway:  edge_listener::0.0.0.0:10000
sidecar1: inbound_listener::0.0.0.0:15001
sidecar2: inbound_listener::0.0.0.0:15002
```

One listener per proxy, on all interfaces *inside its container*. What the
outside world can reach is decided by Docker's port publishing (see the
port map in [ARCHITECTURE.md](ARCHITECTURE.md#port-map)).

### `/clusters`: health, active requests and success counts per endpoint

Gateway (excerpt, both instances healthy):

```
backend_cluster::default_priority::max_connections::50
backend_cluster::default_priority::max_pending_requests::25
backend_cluster::default_priority::max_requests::100
backend_cluster::default_priority::max_retries::3
backend_cluster::172.19.0.7:15001::hostname::sidecar1
backend_cluster::172.19.0.7:15001::health_flags::healthy
backend_cluster::172.19.0.7:15001::rq_success::241
backend_cluster::172.19.0.7:15001::rq_error::8
backend_cluster::172.19.0.9:15002::hostname::sidecar2
backend_cluster::172.19.0.9:15002::health_flags::healthy
backend_cluster::172.19.0.9:15002::rq_success::122
backend_cluster::172.19.0.9:15002::rq_error::4
```

Sidecar 1 (excerpt):

```
local_app::default_priority::max_connections::50
local_app::127.0.0.1:8000::health_flags::healthy
local_app::127.0.0.1:8000::cx_active::1
local_app::127.0.0.1:8000::rq_success::966
local_app::127.0.0.1:8000::rq_error::19
```

- `health_flags`: `healthy`, or `/failed_active_hc` when active health
  checks fail.
- `cx_active` / `rq_active`: connections and requests open right now.
- `rq_success` / `rq_error`: completed requests by outcome. The errors here
  are the deliberate `/api/fail` calls and the dead-backend tests.
- `success_rate::-1`: outlier detection isn't configured, so Envoy doesn't
  compute a success rate.
- The gateway shows the sidecars by Docker IP (`172.19.0.7`, `172.19.0.9`)
  with their DNS name in `hostname`; the sidecar shows the app on
  `127.0.0.1`.

### `/stats?filter=upstream_rq`: upstream requests by response class

From the gateway at the start of the evidence run:

```
cluster.backend_cluster.upstream_rq_total: 491
cluster.backend_cluster.upstream_rq_2xx: 476
cluster.backend_cluster.upstream_rq_4xx: 1
cluster.backend_cluster.upstream_rq_5xx: 27
cluster.backend_cluster.upstream_rq_retry: 16
cluster.backend_cluster.upstream_rq_timeout: 2
cluster.backend_cluster.upstream_rq_pending_overflow: 23
```

The two kinds of counter measure different things, which is why
2xx + 4xx + 5xx (504) doesn't equal the total (491):

- `upstream_rq_total` counts every **attempt** actually sent to a sidecar. A
  request retried 3 times adds 4. (Checked by sending one
  `/api/fail?code=503`: the total went up by 4 and `upstream_rq_retry` by 3.)
- The response classes count the **final response** to each client request,
  once, including responses Envoy generated itself without contacting a
  sidecar. The 23 circuit-breaker rejections are in `upstream_rq_5xx` but
  not in `upstream_rq_total`, because they never reached a backend.

### `/config_dump`: the running configuration matches the YAML

The dump is what Envoy actually loaded, so it's the way to prove a config
change took effect. Highlights from the gateway's dump, each matching
`envoy/gateway.yaml`:

```
http filters: [envoy.filters.http.local_ratelimit, envoy.filters.http.router]
route /maintenance                 direct_response
route /api/spark/jobs/instance-1-  instance1_cluster  timeout 10s
route /api/spark/jobs/instance-2-  instance2_cluster  timeout 10s
route /api/spark/jobs              backend_cluster    timeout 120s  (no retry policy)
route /health                      backend_cluster    timeout 5s
route /api/                        backend_cluster    timeout 15s   num_retries 3, per_try_timeout 5s
circuit breakers: max_connections 50, max_pending_requests 25, max_requests 100, max_retries 3
health check: timeout 2s, interval 5s, no_traffic_interval 5s, unhealthy 3, healthy 2
```

One thing that looks wrong but isn't: `healthy_panic_threshold` appears as
`{}` in the dump. The dump is protobuf JSON, which leaves out fields set to
their zero value, so `{}` means `{ value: 0 }`, panic mode off, as
configured.

## Counters to watch (spec Section 9.2)

Snapshot taken by `capture-evidence.ps1` before and after its scenarios
([evidence/stats-counters.txt](../evidence/stats-counters.txt)):

| Counter | Before | After | Change | What it counted during the demo |
|---|---|---|---|---|
| `cluster.backend_cluster.upstream_rq_total` | 491 | 718 | 227 | Attempts the gateway sent to the sidecars, each retry counted separately. Requests stopped by the rate limiter or circuit breaker never reach a sidecar and aren't counted, which is why this is far below `downstream_rq_total` |
| `cluster.backend_cluster.upstream_rq_retry` | 16 | 30 | 14 | Retries: 3 for `/api/fail?code=503`, 2 for the slow request (3 tries), and 9 for the failover requests that hit the stopped instance |
| `cluster.backend_cluster.upstream_rq_pending_overflow` | 23 | 48 | 25 | Requests rejected by the circuit breaker: exactly the 25 `UO` responses in the circuit breaker test |
| `cluster.backend_cluster.upstream_rq_timeout` | 2 | 3 | 1 | Requests that hit the 15 s route timeout: the one `/api/slow?seconds=20` call |
| `cluster.backend_cluster.health_check.failure` | 18 | 26 | 8 | Failed health checks while sidecar2 was stopped (failover) and while both apps were stopped (dead backend) |
| `http.edge_http.downstream_rq_total` | 1,058 | 1,705 | 647 | Every request clients sent to port 10000, including the 500 from the rate-limit test and the 100 from the circuit breaker test |
| `edge_rate_limiter.http_local_rate_limit.rate_limited` | 544 | 937 | 393 | Requests answered `429` by the token bucket: exactly the 393 `RL` responses in the rate-limit test |

The "before" values are not zero because the tests and manual checks
before the evidence run had already moved them.

## Gateway stats versus the sum of the sidecars

At the start of the evidence run, the gateway had sent 491 requests to the
sidecars, but the sidecars had sent 989 + 539 = **1,528** requests to their
apps. The gap has three causes, and the numbers account for it:

1. **The gateway's health checks.** Every 5 s the gateway health-checks each
   sidecar, and the sidecar forwards that check to the app as an ordinary
   request. The gateway doesn't count its health checks in
   `upstream_rq_total`, but the sidecars count them. Sidecar 2 had been up
   2,052 s: about 410 health checks + 126 requests from the gateway ≈ 539. ✔
2. **Counters reset at different times.** Sidecar 1 had been up 3,672 s,
   but the gateway only 2,649 s. The gateway was restarted in between, and
   the *previous* gateway's health checks (about 1,023 s ÷ 5 ≈ 205) are in
   sidecar 1's count but not in the current gateway's.
3. **Requests that skip the gateway.** Direct calls to `localhost:15001`
   (proof 2, manual checks) reach sidecar 1 without passing the gateway.

Sidecar 1: about 530 health checks + 249 from the gateway + about 205 from
the earlier gateway ≈ 984, against 989 counted. The sidecars' own health
checks of their apps don't appear anywhere in these counts, because Envoy
counts health checks separately.

Retries don't contribute to the gap: the gateway counts each retry as a
separate upstream request, and each one also arrives at a sidecar as a
separate request, so both sides count it the same way.

## Prometheus metrics

Every proxy serves all of its stats in Prometheus text format at
`/stats/prometheus`. No Prometheus server was used, so the raw output was
captured instead ([evidence/prometheus](../evidence/prometheus), about
1,500 lines for the gateway):

```
# TYPE envoy_cluster_upstream_rq_total counter
envoy_cluster_upstream_rq_total{envoy_cluster_name="backend_cluster"} 491
envoy_cluster_upstream_rq_total{envoy_cluster_name="instance1_cluster"} 3
```

The same counters as `/stats`, with the cluster name moved into a label.
A Prometheus server would scrape it with a job like:

```yaml
scrape_configs:
  - job_name: envoy
    metrics_path: /stats/prometheus
    static_configs:
      - targets: ["gateway:9901", "sidecar1:9902", "sidecar2:9903"]
```

## Latency with and without the sidecar

From `load/run-load-test.ps1`: 20 s per scenario at a fixed 80 requests per
second (below the 100/s rate limit, so the limiter doesn't distort the
numbers), calling `GET /api/tables/orders/schema`. Run on 2026-12-19 at
15:22. All 6,400 requests returned 200
([load/results](../load/results)).

| Scenario | Path | Median | p95 | p99 |
|---|---|---|---|---|
| `app-direct` | hey → app (no proxy) | 7.3 ms | 8.5 ms | 19.6 ms |
| `sidecar-only` | hey → sidecar → app | 7.6 ms | 9.7 ms | 19.8 ms |
| `gateway-2-inst` | hey → gateway → sidecars → apps | 5.4 ms | 8.7 ms | 18.8 ms |
| `gateway-1-inst` | same, instance 2 stopped | 8.0 ms | 9.4 ms | 20.2 ms |

How `app-direct` reaches an app bound to loopback: the `hey` container joins
sidecar 1's network namespace (`--network container:<sidecar1>`), the same
trick the app itself uses.

**Reading the numbers honestly:**

- **The sidecar hop costs about 0.3 ms at the median and 1.2 ms at p95**
  (`app-direct` → `sidecar-only`).
- **The gateway run came out *faster* than calling the app directly.** That
  can't be literally true, since it does strictly more work. The differences
  are smaller than the run-to-run noise. The PostgreSQL server is shared
  with Project 2, and the spec warns that latency varies between runs. The
  conclusion is that both proxies together cost around a millisecond, which
  is too little to measure reliably at this load.
- **One instance versus two makes little difference at 80 requests per
  second**, because one instance isn't busy at that rate. The value of the
  second instance in this project is availability: in the failover test,
  stopping one instance cost the clients no errors.

## Traffic walkthrough

One request, followed from `curl` to PostgreSQL and back, using the real log
lines captured by `capture-evidence.ps1`
([evidence/access-logs/03-query.log](../evidence/access-logs/03-query.log)).

### The request

```powershell
curl.exe -s -i -H "x-request-id: evidence-query" -X POST http://localhost:10000/api/query `
  -H "Content-Type: application/json" `
  --data-binary '{"sql":"SELECT customer_type, count(*) AS customers FROM customers GROUP BY customer_type ORDER BY 2 DESC"}'
```

The response, 0.15 s later as measured by the script:

```
HTTP/1.1 200 OK
x-backend-instance: instance-2
x-envoy-attempt-count: 1
{"columns":["customer_type","customers"],"row_count":3,
 "rows":[{"customer_type":"Regular","customers":70153},
         {"customer_type":"Premium","customers":21715},
         {"customer_type":"VIP","customers":7801}]}
```

### Hop 1: client → gateway (port 10000)

The request enters through Docker Desktop's port forwarding and reaches
`edge_listener`. The HTTP connection manager keeps the `x-request-id` the
client supplied (it would generate one otherwise). The rate limiter takes a
token. The router matches the `/api/` route (15 s timeout, retries on), and
round robin picks sidecar 2, which is healthy.

Gateway access log line:

```json
{"proxy":"gateway","method":"POST","path":"/api/query","response_code":200,"response_flags":"-",
 "duration_ms":130,"attempts":1,"upstream_cluster":"backend_cluster","upstream_host":"172.19.0.9:15002",
 "backend_instance":"instance-2","request_id":"evidence-query","start_time":"2026-12-19T20:20:08.341Z"}
```

### Hop 2: gateway → sidecar 2 (port 15002)

The request arrives at sidecar 2's `inbound_listener` **1 ms** after the
gateway received it (start times `.341` → `.342`). The sidecar matches its
`/` route and forwards to `local_app` at `127.0.0.1:8001`.

Sidecar 2 access log line, with the same request id:

```json
{"sidecar":"instance-2","method":"POST","path":"/api/query","response_code":200,"response_flags":"-",
 "duration_ms":129,"upstream_service_time_ms":"129","upstream_host":"127.0.0.1:8001",
 "request_id":"evidence-query","start_time":"2026-12-19T20:20:08.342Z"}
```

### Hop 3: sidecar → app → PostgreSQL

The FastAPI app checks that the query is a single `SELECT`, takes a
connection from its asyncpg pool, and runs the query inside a read-only
transaction against `retail_dw` on the Project 2 PostgreSQL server. The
`GROUP BY` scans the 99,669 cleaned customers from Project 2 and returns 3
rows. The app adds `X-Backend-Instance: instance-2` and returns JSON.

### Where the time went

| Segment | Time | Source |
|---|---|---|
| App + PostgreSQL | 129 ms | Sidecar's `upstream_service_time_ms` |
| Sidecar 2 total | 129 ms | Sidecar's `duration_ms` (its own overhead rounds to 0) |
| Gateway total | 130 ms | Gateway's `duration_ms`: sidecar time + about 1 ms for the hop |
| Client total | about 150 ms | Measured by the script; the extra 20 ms is Windows → Docker Desktop networking and curl itself |

Almost all of the time is the database query. The two proxies together
added about 1 ms. The durations disagree between the two proxies, as they
should: the gateway's duration includes the sidecar hop.

### Counters this request moved

Each of these went up by one for this request:

| Proxy | Counter |
|---|---|
| gateway | `http.edge_http.downstream_rq_total`, `http.edge_http.downstream_rq_2xx` |
| gateway | `cluster.backend_cluster.upstream_rq_total`, `upstream_rq_2xx`, `upstream_rq_200` |
| gateway | `edge_rate_limiter.http_local_rate_limit.ok` (a token was available) |
| sidecar 2 | `http.inbound_http.downstream_rq_total`, `http.inbound_http.downstream_rq_2xx` |
| sidecar 2 | `cluster.local_app.upstream_rq_total`, `upstream_rq_2xx`, `upstream_rq_200` |

Nothing moved on sidecar 1, and no retry, timeout or overflow counter moved
anywhere. `x-envoy-attempt-count: 1` and `"attempts":1` confirm one try.
