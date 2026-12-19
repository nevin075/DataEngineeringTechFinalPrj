# Envoy as an API Gateway

The gateway is the only thing clients talk to. It listens on port 10000,
decides where each request goes, protects the backends from too much
traffic and from each other's failures, and writes one access log line per
request. Its configuration is [`envoy/gateway.yaml`](../envoy/gateway.yaml).

Validate it before running it:

```powershell
docker run --rm -v "${PWD}/envoy:/cfg" envoyproxy/envoy:v1.31-latest --mode validate -c /cfg/gateway.yaml
```

## The four building blocks

Every Envoy configuration is built from the same four objects. In this file:

| Object | Name in gateway.yaml | What it does here |
|---|---|---|
| Listener | `edge_listener` | Accepts connections on `0.0.0.0:10000` |
| Filter chain | HTTP connection manager + two HTTP filters | Parses HTTP, generates `x-request-id`, writes the access log, runs the rate limiter and then the router |
| Route | `edge_routes` → virtual host `data_api` | Matches the path and picks a cluster, timeout and retry policy |
| Cluster | `backend_cluster`, `instance1_cluster`, `instance2_cluster` | The upstream endpoints (the sidecars), with load balancing, health checks and circuit breakers |

### Filter order

HTTP filters run in the order they are listed:

1. `envoy.filters.http.local_ratelimit`: takes a token from the bucket, or
   answers `429` itself. A rate-limited request never reaches the router.
2. `envoy.filters.http.router`: must be last. It matches a route and sends
   the request upstream.

Putting the rate limiter first matters: rejected traffic costs the backends
nothing.

## Routes

| Order | Match | Cluster | Timeout | Retries | Why |
|---|---|---|---|---|---|
| 1 | path `/maintenance` | none (`direct_response`) | n/a | n/a | Bonus: Envoy answers 503 with a maintenance message itself |
| 2 | prefix `/api/spark/jobs/instance-1-` | `instance1_cluster` | 10 s | none | Job status lives in the memory of the instance that ran the job (see below) |
| 3 | prefix `/api/spark/jobs/instance-2-` | `instance2_cluster` | 10 s | none | Same, for instance 2 |
| 4 | prefix `/api/spark/jobs` | `backend_cluster` | 120 s | **none** | Job submission: slow and not idempotent |
| 5 | path `/health` | `backend_cluster` | 5 s | none | A manual health check should answer quickly |
| 6 | prefix `/api/` | `backend_cluster` | 15 s | 3 retries, 5 s per try | Every other API call: reads, so retrying is safe |
| | anything else | none | | | No route: Envoy answers 404 with flag `NR` |

Routes are checked top to bottom, and the first match wins, so the
specific job-status prefixes come before the general `/api/spark/jobs`.

There is deliberately **no catch-all `/` route**. With a catch-all, every
path would match something and the `NR` flag could never appear; without
one, `/no-such-path` gets a 404 from Envoy without touching a backend
([evidence 07](../evidence/access-logs/07-no-route.log)).

### Routing job status to the owning instance

`POST /api/spark/jobs` is load balanced like everything else, but each
instance keeps its job registry in memory. With plain round robin, a status
lookup has a 50% chance of reaching the instance that never saw the job and
getting 404. This was a real defect found while testing.

The fix uses routing alone, with no change to the application: job ids
start with the instance name (`instance-2-a3ddc4d3`), and routes 2 and 3
send `/api/spark/jobs/instance-N-...` to a single-endpoint cluster for that
instance. In the evidence, all four lookups returned 200 from the right
instance ([evidence 10](../evidence/access-logs/10-spark-job-routing.log)).
A production system would keep jobs in a shared store (for example a
PostgreSQL table) so any instance could answer.

## Timeouts and retries, justified

| Setting | Value | Reasoning |
|---|---|---|
| `connect_timeout` | 2 s | Connecting to a sidecar on the same Docker network takes about a millisecond; 2 s only matters when something is wrong. In the failover test it was visible: a stopped container doesn't refuse connections, so each request to it waited the full 2 s before being retried elsewhere (see [TROUBLESHOOTING](TROUBLESHOOTING.md)) |
| Route timeout `/api/` | 15 s | Covers a heavy `/api/query` (the 100k-row `GROUP BY` in the evidence took 130 ms) with lots of headroom, and lets `/api/slow?seconds=20` demonstrate a gateway timeout |
| `per_try_timeout` | 5 s | Three slow tries fit inside the 15 s overall budget. A single stuck instance can't use up the whole budget |
| `num_retries` | 3 | Enough to get past one failing instance several times over; more would just multiply load during an outage |
| `retry_on` | `5xx,reset,connect-failure` | Server errors and broken connections are worth retrying. A `400` for a rejected query is the client's fault and is never retried ([evidence 05](../evidence/access-logs/05-rejected-query-not-retried.log): 1 attempt) |
| `retry_host_predicate: previous_hosts` | | A retry prefers an instance that hasn't been tried yet. In the retry evidence the first try went to instance 1 and the next went to instance 2 |
| Route timeout `/api/spark/jobs` | 120 s, no retries | See question 1 below |
| `include_attempt_count_in_response` | true | Adds `x-envoy-attempt-count` to responses, so a client can see a retry happen |

The sidecars' timeouts are set *longer* than the gateway's (30 s default,
120 s for Spark), so the edge always decides when to give up. If a
sidecar's timeout were shorter, it would cut requests off before the
gateway's limit applied.

## Cluster settings

```yaml
- name: backend_cluster
  type: STRICT_DNS            # re-resolves sidecar1 / sidecar2 every 5 s
  lb_policy: ROUND_ROBIN
  common_lb_config:
    healthy_panic_threshold: { value: 0 }
```

**Panic mode is off.** By default, once fewer than 50% of hosts are
healthy, Envoy ignores health and sends traffic to every host ("panic
mode"), on the theory that some service beats none. With threshold 0, when
every instance is down, clients get an immediate `503 no healthy upstream`
(flag `UH`, in 0 ms) instead of waiting through retries against hosts that
are known to be dead ([evidence 14](../evidence/access-logs/14-dead-backend.log)).

### Health checks

```yaml
health_checks:
  - timeout: 2s
    interval: 5s
    no_traffic_interval: 5s
    unhealthy_threshold: 3
    healthy_threshold: 2
    http_health_check: { path: "/health" }
```

- The check goes **through the sidecar** to the app's `/health`, which runs
  `SELECT 1` against PostgreSQL and reads the Spark master's state. A
  failure anywhere on that path marks the instance unhealthy.
- `no_traffic_interval: 5s` is not in the spec's sample, and without it the
  sample doesn't behave as expected. Envoy checks a cluster that has had no
  recent traffic only every 60 s by default, so a dead app could go unnoticed
  for a minute.
- `unhealthy_threshold: 3` applies to timeouts and connection failures. A
  **503** response from `/health` marks the host unhealthy immediately, which
  is why both instances went unhealthy within about 2 s of their apps being
  stopped ([clusters-output/02-unhealthy.txt](../evidence/clusters-output/02-unhealthy.txt)).
- `healthy_threshold: 2` means two good checks (about 10 s) before traffic
  returns. The apps came back after 10.7 s and 6.9 s.

### Circuit breakers

```yaml
circuit_breakers:
  thresholds:
    - priority: DEFAULT
      max_connections: 50
      max_pending_requests: 25
      max_requests: 100
      max_retries: 3
```

These are half the spec's sample values, for two reasons:

1. **They fit the backend.** Each instance is one uvicorn process with at
   most 10 database connections. Fifty concurrent connections across both
   instances is already more than they can do useful work on at once.
2. **They can actually trip.** The rate limiter lets at most 100 requests
   through in a burst. At the sample values (100 connections + 50 pending),
   the circuit breaker could never overflow before the rate limiter
   rejected the traffic. At 50 + 25, a burst of 100 slow requests overflows
   by 25, and the evidence shows exactly that: 75 served, 25 rejected with
   flag `UO` ([evidence 12](../evidence/access-logs/12-circuit-breaker.log)).

The thresholds apply to the whole cluster, both instances together.
`max_retries: 3` caps how many retries can be in flight at once, so a
widespread failure can't turn into a retry storm.

## Local rate limiting

```yaml
token_bucket:
  max_tokens: 100
  tokens_per_fill: 100
  fill_interval: 1s
```

A token bucket shared by all clients: up to 100 requests in a burst,
refilled to 100 every second. Over the limit, the filter answers `429` and
adds `x-local-rate-limit: true`, so a client can tell Envoy's 429 from an
application's. In the evidence, `hey` sent 500 requests at 50 concurrency
(about 6,650 requests per second): 107 got through, 393 got `429` with flag
`RL`, and the counter `edge_rate_limiter.http_local_rate_limit.rate_limited`
went up by exactly 393 ([evidence 11](../evidence/access-logs/11-rate-limited.log)).

It's local: each Envoy has its own bucket. With several gateways, the
effective limit would multiply; a global limit needs an external rate limit
service, which the spec excludes.

## Access log

The gateway writes one JSON line per request to stdout
(`docker compose logs gateway`):

| Field | Source | Why it's there |
|---|---|---|
| `response_code`, `response_flags` | `%RESPONSE_CODE%`, `%RESPONSE_FLAGS%` | What happened, and *why*: the flags explain every Envoy-generated error |
| `duration_ms` | `%DURATION%` | Total time at the gateway, including the sidecar hop and retries |
| `upstream_host`, `upstream_cluster` | `%UPSTREAM_HOST%`, `%UPSTREAM_CLUSTER%` | Which sidecar served it (the last attempt, if retried) |
| `attempts` | `%UPSTREAM_REQUEST_ATTEMPT_COUNT%` | 1 = no retry; 0 = never sent upstream (NR, UH, RL, UO) |
| `request_id` | `%REQ(X-REQUEST-ID)%` | Generated here, logged by the sidecar too: one request can be followed across both proxies |
| `backend_instance` | `%RESP(X-BACKEND-INSTANCE)%` | Which app instance answered (null if none did) |

## Questions the documentation must answer (spec Section 7.3)

### 1. Why does the Spark submission route have a different timeout, and why is it excluded from the retry policy?

**The timeout:** starting a Spark job can be slow. If the SparkSession isn't
running yet, the first job has to start an application on the cluster and
get executors. The default 15 s API timeout would cut that off, so
`/api/spark/jobs` gets 120 s. (In this implementation the endpoint queues
the job and returns `202` at once, but a synchronous submission, which is
what the route is sized for, could take much longer.)

**No retries:** a `POST` that starts a job is **not idempotent**. If the
gateway timed out waiting for a response and retried, the first job might
still be running, and the retry would start a second copy of the same job.
That's the "long Spark submissions run more than once" problem from the
spec's tips. Reads like `/api/tables` can be repeated safely; job
submissions can't, so the submit route has no `retry_policy` at all.

### 2. What do UF, URX and NR mean, and how did you make each appear?

| Flag | Meaning | How it was produced | Evidence |
|---|---|---|---|
| **NR** | **No route**: no route matched the request, so Envoy answered 404 itself without calling any upstream | `GET /no-such-path`. The gateway has no catch-all route, so this path matches nothing | [07-no-route.log](../evidence/access-logs/07-no-route.log): `response_code 404, response_flags NR, attempts 0, upstream_host null, duration_ms 0` |
| **URX** | **Upstream retry limit exceeded**: every try failed, and Envoy gave up after the configured retries | `GET /api/fail?code=503`. The app returns 503 every time, so the gateway tried 4 times (1 + 3 retries) | [04-retried-request.log](../evidence/access-logs/04-retried-request.log): gateway `503 URX attempts 4`, client saw `x-envoy-attempt-count: 4`; one sidecar line per attempt (one on instance 1, three on instance 2) |
| **UF** | **Upstream connection failure**: Envoy couldn't open a connection to the upstream host | Stopped the app container while its sidecar kept running (`docker compose stop backend1`), then called the sidecar. Nothing was listening on 127.0.0.1:8000, so the connection was refused | [14-dead-backend.log](../evidence/access-logs/14-dead-backend.log): sidecar 1 `503 UF upstream_host 127.0.0.1:8000` |

UF appears at the gateway too when it can't connect to a sidecar and no
retry succeeds. In the failover test, the gateway did fail to connect to the
stopped `sidecar2`, but `retry_on: connect-failure` retried each of those
requests on instance 1, which succeeded, so the final log line shows
`200 -` with `attempts 2` rather than UF. Retries hide connection failures
from the client, which is the point.

Other flags seen during the project:

| Flag | Meaning | Seen in |
|---|---|---|
| `UH` | No healthy upstream (all hosts failed health checks) | Gateway, both apps stopped ([14](../evidence/access-logs/14-dead-backend.log)) |
| `UT` | Upstream request timeout | Gateway, `/api/slow?seconds=20` after 15 s ([06](../evidence/access-logs/06-gateway-timeout.log)) |
| `UO` | Upstream overflow (circuit breaker) | Gateway, 25 of 100 slow requests ([12](../evidence/access-logs/12-circuit-breaker.log)) |
| `RL` | Rate limited by the local rate limit filter | Gateway, 393 of 500 requests ([11](../evidence/access-logs/11-rate-limited.log)) |
| `DC` | Downstream connection termination | Sidecars, when the gateway's 5 s per-try timeout closed the connection mid-request ([06](../evidence/access-logs/06-gateway-timeout.log)) |

### 3. What happens to an in-flight request when the circuit breaker's `max_pending_requests` is reached, and what does the client see?

**Requests already in flight are not affected.** The circuit breaker never
cancels work in progress: requests that already have a connection keep
running, and requests already waiting in the pending queue keep waiting for
a connection.

What it stops is **new** requests. When all 50 connections are busy and 25
requests are already queued, the next request can neither get a connection
nor join the queue. Envoy rejects it **immediately**, without contacting a
backend:

- **The client sees** `503 Service Unavailable` within milliseconds. Envoy
  adds the header `x-envoy-overloaded: true`, and the body is Envoy's short
  plain-text "upstream connect error or disconnect/reset before headers"
  message with reset reason "overflow".
- **The access log** shows `response_flags: UO` (upstream overflow) and
  `attempts: 1` with no upstream host.
- **The counter** `cluster.backend_cluster.upstream_rq_pending_overflow` goes
  up by one for each rejection.
- **It is not retried.** Retrying into a full cluster would only add load.

In the evidence, 100 requests to `/api/slow?seconds=3` arrived at once:
50 got connections, 25 queued, and 25 were rejected with `503 UO` at once.
The 75 that got in all returned 200 (37 on instance 1, 38 on instance 2),
and `upstream_rq_pending_overflow` rose by exactly 25
([evidence 12](../evidence/access-logs/12-circuit-breaker.log),
[stats-counters.txt](../evidence/stats-counters.txt)).

Failing fast is the point: the client finds out at once that the system is
saturated, instead of piling more waiting requests onto backends that are
already full.
