# Demo Video Script (10 to 15 minutes)

The spec's four segments, with the commands to run and what to say. Record
the screen with narration; the system has to be shown running, not
described. Have three windows ready: a PowerShell terminal in the project
folder, a second terminal for following logs, and the architecture diagram
from [ARCHITECTURE.md](ARCHITECTURE.md) open on GitHub.

Before recording: start everything and check that both instances are
healthy, so the recording doesn't start with a 2-minute wait.

```powershell
.\scripts\start-all.ps1
```

---

## Segment 1: Overview (about 2 minutes)

**Show:** the architecture diagram, then the port map.

**Say, in your own words:**

- "This project puts two layers of Envoy in front of a small FastAPI data
  service. Clients only ever talk to the gateway on port 10000."
- "The gateway handles routing, timeouts, retries, the circuit breaker, rate
  limiting and load balancing across two instances."
- "Each instance has its own sidecar Envoy. The app binds to 127.0.0.1, so
  the sidecar is the only way in. In Docker, the app shares its sidecar's
  network namespace; that's how the sidecar can reach the app's loopback."
- "The data is the retail warehouse from Project 2, in PostgreSQL, plus the
  Spark cluster. This stack joins Project 2's Docker network rather than
  copying those services."
- "Everything resilience-related lives in Envoy config. The Python code has
  no retries, no timeouts and no request logging."

---

## Segment 2: Live execution (5 to 6 minutes)

### Start the stack (about 1 minute)

```powershell
docker compose ps
curl.exe -s http://localhost:9901/clusters | findstr health_flags
```

**Say:** "Five containers: the gateway, two sidecars and two app instances.
The gateway's admin page shows both sidecars healthy. Its health checks go
through each sidecar to the app's /health endpoint, which runs a real query
on PostgreSQL and checks the Spark master."

### Serve traffic (about 2 minutes)

In the second terminal, follow both proxies' logs:

```powershell
docker compose logs -f --tail 0 gateway sidecar1 sidecar2
```

In the first terminal:

```powershell
curl.exe -s http://localhost:10000/api/tables
Invoke-RestMethod -Method Post -Uri http://localhost:10000/api/query -ContentType application/json -Body '{"sql":"SELECT customer_type, count(*) AS customers FROM customers GROUP BY customer_type"}'
1..6 | % { curl.exe -s -D - -o NUL http://localhost:10000/api/tables | findstr /i x-backend-instance }
```

**Say:** "This is real Project 2 data: about 100,000 customers grouped by
type. Every response carries an X-Backend-Instance header set by the app, so
you can see round robin alternating between instance 1 and instance 2."

### The same request in both proxies' logs (about 2 minutes)

```powershell
curl.exe -s -H "x-request-id: demo-001" http://localhost:10000/api/tables/customers/schema
docker compose logs gateway sidecar1 sidecar2 | findstr demo-001
```

**Say, pointing at the two lines:**

- "Same request id in both lines. The gateway logs it and so does the
  sidecar that served it."
- "The gateway's upstream_host is the sidecar on port 15001 or 15002, never
  the app's port 8000. That's one proof the sidecar is in the path."
- "The sidecar's upstream_host is 127.0.0.1 on the app's port."
- "The durations differ, and they should. The gateway's time includes the
  sidecar hop. upstream_service_time_ms is how long the app itself took."

(Wait a few seconds if a line is missing: Envoy flushes its logs in
batches.)

---

## Segment 3: Results walkthrough (3 to 4 minutes)

### Trigger a retry (about 30 seconds)

```powershell
curl.exe -s -D - -o NUL "http://localhost:10000/api/fail?code=503" | findstr /i "HTTP attempt"
```

**Say:** "The app returns 503 on purpose. The gateway retried it three times,
four attempts in total, and the response header shows it. The access log
flag is URX, retry limit exceeded. A 400 for a rejected query is never
retried, because it's the client's fault."

### Trigger the rate limiter (about 45 seconds)

```powershell
docker run --rm --network data430-project2_default williamyeh/hey -n 500 -c 50 http://gateway:10000/api/tables
curl.exe -s http://localhost:9901/stats | findstr rate_limited
```

**Say:** "500 requests at once against a token bucket of 100 per second.
Most get 429 straight from Envoy and never reach a backend. The
rate_limited counter matches the number of 429s."

### Kill an instance and show failover (about 1.5 minutes)

```powershell
docker compose stop backend2
Start-Sleep 3
curl.exe -s http://localhost:9901/clusters | findstr health_flags
1..6 | % { curl.exe -s -o NUL -w "%{http_code} " http://localhost:10000/api/tables }
docker compose start backend2
```

**Say:**

- "I stopped instance 2's app but left its sidecar running. Within a couple
  of seconds the gateway marks it failed_active_hc. The sidecar answers the
  health check with a 503, which Envoy treats as an immediate failure."
- "Every request still returns 200; they all go to instance 1 now."
- "When I start it again, two good health checks, about 10 seconds, bring it
  back."

### Show the admin interface and the counters that moved (about 1 minute)

```powershell
curl.exe -s http://localhost:9901/server_info | findstr /i "version state"
curl.exe -s http://localhost:9901/listeners
curl.exe -s http://localhost:9901/stats | findstr "upstream_rq_retry: upstream_rq_pending_overflow upstream_rq_timeout health_check.failure"
```

**Say:** "server_info shows the version and that the proxy is live.
listeners shows port 10000 bound. These counters moved during the demo:
retries from the failing endpoint, health-check failures from killing
instance 2, rate-limited requests from the burst. The admin interface has no
authentication, so it's published on localhost only and should never be
exposed publicly."

---

## Segment 4: Reflection (1 to 2 minutes)

**Talk through, in your own words:**

- **Challenges:** health checks ran only once a minute until I found
  `no_traffic_interval`; the circuit breaker couldn't trip at the sample
  limits because the rate limiter always fired first; job status lookups
  failed half the time until I routed them by job id.
- **What the sidecar cost:** one more hop (about 0.3 ms at the median in the
  load test), one more process and one more config file per instance.
- **What it bought:** the app is unreachable except through its sidecar,
  the Python code has no resilience logic at all, and every instance logs
  and reports identically. Adding instance 2 was a config change, not a code
  change.
- **What I learned:** response flags explain almost every Envoy error in one
  log line, and resilience settings have to be sized together: the rate
  limit, the circuit breaker, the retries and the timeouts all interact.
- **What's missing for production:** TLS at the gateway, authentication,
  mTLS between sidecars, and a firewalled admin interface.

---

## If something goes wrong while recording

| Problem | Fix |
|---|---|
| `health_flags` not healthy at the start | Wait 15 s; check `docker compose logs backend1` |
| A log line missing from `findstr` | Wait a few seconds and run it again |
| After stopping a sidecar, the app has no network | `docker compose restart sidecar2 backend2` |
| `hey` image download is slow | Run the `hey` command once before recording |

---

## End-of-week-2 checkpoint session (30 minutes)

The spec's final session uses the same material in a different order:

| Segment | Minutes | Use |
|---|---|---|
| Architecture | 7 | Segment 1 above, plus "why a sidecar and not just a gateway" from [ARCHITECTURE.md](ARCHITECTURE.md#why-a-sidecar-and-not-just-a-gateway) |
| Live demonstration | 12 | Segments 2 and 3 |
| Configuration walkthrough | 6 | One gateway block: the `/api/` route's retry policy, explained line by line in [ENVOY_GATEWAY.md](ENVOY_GATEWAY.md#timeouts-and-retries-justified). One sidecar block: the `local_app` cluster with its health check and circuit breakers |
| Questions | 5 | Likely questions: the three in spec Section 7.3, answered in [ENVOY_GATEWAY.md](ENVOY_GATEWAY.md#questions-the-documentation-must-answer-spec-section-73) |
