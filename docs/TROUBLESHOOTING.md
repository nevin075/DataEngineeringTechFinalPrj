# Troubleshooting

Every problem below actually happened while building this project. Each
entry gives the symptom, how it was diagnosed, and the fix.

## Quick diagnosis

When a request fails, start with the gateway's access log line and read the
`response_flags` field. It tells you which layer gave up, and why.

```powershell
docker compose logs --tail 20 gateway sidecar1 sidecar2
curl.exe -s http://localhost:9901/clusters | findstr health_flags
```

| Flag | Meaning | Where to look next |
|---|---|---|
| `-` | Envoy saw nothing wrong; the status code came from the app | The app's logs: `docker compose logs backend1` |
| `NR` | No route matched | The path: only `/health`, `/maintenance` and `/api/...` are routed |
| `UH` | No healthy upstream | `/clusters` on 9901: which instance is unhealthy, then that sidecar's `/clusters` on 9902/9903 |
| `UF` | Couldn't connect upstream | The next layer down isn't listening: the sidecar (at the gateway) or the app (at a sidecar) |
| `URX` | Retries exhausted | Every try failed; the sidecar lines with the same `request_id` show each try |
| `UT` | Route timeout | The app was too slow; check `upstream_service_time_ms` in the sidecar line |
| `UO` | Circuit breaker overflow | Too many concurrent requests; `upstream_rq_pending_overflow` on 9901 |
| `RL` | Rate limited | More than 100 requests in a second; `edge_rate_limiter...rate_limited` on 9901 |
| `DC` | The client hung up | At a sidecar, usually the gateway's 5 s per-try timeout closing the connection |

## Envoy and the proxy layer

### A stopped app took up to a minute to be marked unhealthy

**Symptom:** after stopping the app, the sidecar's `/clusters` still showed
`healthy` 16 s later, with a 5 s check interval and `unhealthy_threshold: 3`.

**Diagnosis:** `/stats?filter=health_check` showed
`health_check.attempt: 1` after 26 s, so Envoy had checked only once.
Envoy uses `no_traffic_interval` (60 s by default) instead of `interval`
while a cluster has had no recent traffic, and a test cluster usually has
none.

**Fix:** `no_traffic_interval: 5s` on every health check. Afterwards a stopped
app was marked unhealthy in about 11 s at the sidecar, and in about 2 s at
the gateway (see the next entry). The spec's sample config doesn't set this,
and proof 4 ("unhealthy within a few seconds") would have failed without it.

### The gateway marked instances unhealthy faster than the threshold allows

**Symptom:** after stopping an app, the gateway showed `/failed_active_hc`
within 1 to 2 s, faster than 3 failed checks 5 s apart.

**Diagnosis:** not a problem. When the app is gone, the sidecar still
answers the gateway's health check, with a `503`. Envoy treats a 503 from a
health check as an immediate failure, regardless of `unhealthy_threshold`.
The threshold applies to timeouts and connection failures.

### Requests still went to hosts marked unhealthy

**Symptom:** in an early run of the evidence script, the gateway's
`/clusters` showed both instances as `/failed_active_hc`, yet the next
request was sent to instance 1 four times and ended `503 URX` instead of
`503 UH`.

**Diagnosis:** a race in the script, not in Envoy. Run on its own, the same
test gave `UH` immediately and `upstream_cx_none_healthy` went up. The admin
page shows new health flags a moment before Envoy's worker threads stop
routing to the host, and the script fired its request in that gap.

**Fix:** a 2-second pause in `capture-evidence.ps1` between detecting the
unhealthy flags and sending the request.

### With every instance down, clients waited through retries

**Symptom (by design, before the fix):** with Envoy's default panic
threshold (50%), once every instance was unhealthy the gateway sent traffic
to all of them anyway ("panic mode"), so each request was retried against
dead hosts.

**Fix:** `healthy_panic_threshold: { value: 0 }` on `backend_cluster`. Now
clients get an immediate `503` with flag `UH`. In `/config_dump` this shows
as `"healthy_panic_threshold": {}`, which is protobuf JSON leaving out a
zero value, not a missing setting.

### Failover requests took 2 seconds each

**Symptom:** with `sidecar2` stopped, 9 of 20 requests took about 2.05 s
instead of 20 ms, though all of them returned 200.

**Diagnosis:** the slow ones had `"attempts":2` in the gateway log. A
stopped container's IP doesn't refuse connections, it just never answers,
so each request sent to it waited the full `connect_timeout: 2s` before
being retried on instance 1. This lasted about 20 s, until the gateway
stopped choosing `sidecar2`: its health checks timed out, and Docker DNS no
longer returned the stopped container's name.

**What to change in production:** a shorter `connect_timeout` (sidecars are
on the same host, so 250 ms would be ample) and outlier detection, which
ejects a host after consecutive connection failures without waiting for
DNS or health checks.

### A stopped sidecar vanished from /clusters instead of showing as unhealthy

**Symptom:** after `docker compose stop sidecar2`, `/clusters` listed only
instance 1.

**Diagnosis:** the gateway finds sidecars by Docker DNS name
(`STRICT_DNS`). Docker removes a stopped container's name, and Envoy drops a
host that no longer resolves. To see `/failed_active_hc` instead, stop the
app (`docker compose stop backend2`) and leave the sidecar running.

### The sidecar's access log was flooded

**Symptom:** a new line every 5 s in `docker compose logs sidecar1`, burying
the requests being traced.

**Diagnosis:** the gateway's health checks pass through the sidecar to the
app, and the sidecar logs them like any other request.

**Fix:** an access log filter in the sidecars that skips requests with
`user-agent: Envoy/HC`, the user agent Envoy's health checker sends.

### Access log lines were missing right after a request

**Symptom:** `docker compose logs gateway | findstr <request-id>` found
nothing immediately after the request, but found it a few seconds later.

**Diagnosis:** Envoy buffers access log output and flushes it periodically.

**Fix:** wait a few seconds before collecting logs. `capture-evidence.ps1`
waits 8 s before reading them.

### The circuit breaker never tripped

**Symptom (found while planning the tests):** with the spec's sample values
(`max_connections: 100`, `max_pending_requests: 50`), a burst of slow
requests produced `429`s but never `UO`.

**Diagnosis:** the rate limiter is the first filter and lets only 100
requests through in a burst, so at most 100 requests ever reach the
circuit breaker, and 100 connections + 50 pending can hold 150.

**Fix:** limits of 50 / 25 / 100, which also suit the backend better (10
database connections per instance). A burst of 100 slow requests now
overflows by 25, as the evidence shows.

### Some rate-limit test failures were circuit-breaker rejections

**Symptom:** the rate-limiter test (500 requests, 50 concurrent) sometimes
showed a few `503`s besides the `429`s.

**Diagnosis:** their flag was `UO`. At 50 concurrent clients, some requests
waited for new connections to open, and the 25-request pending queue
overflowed. Two protections fired in one test; the 503s are not errors.

## Application

### Spark job status returned 404 half the time

**Symptom:** `GET /api/spark/jobs/<id>` through the gateway sometimes found
the job and sometimes returned 404.

**Diagnosis:** the `x-backend-instance` header on the 404s named the other
instance. Jobs are kept in each instance's memory, and round robin sent the
lookup to whichever instance was next.

**Fix:** job ids start with the instance name, and the gateway routes
`/api/spark/jobs/instance-1-...` and `/api/spark/jobs/instance-2-...` to
single-instance clusters. Jobs are also lost when an instance restarts; a
shared store such as a PostgreSQL table would fix both problems properly.

### A query searching for the text 'set' was rejected

**Symptom:** `SELECT ... WHERE city = 'set'` got `400 Keyword not allowed: SET`.

**Diagnosis:** the forbidden-keyword check was also scanning inside quoted
strings.

**Fix:** quoted strings and identifiers are removed before the keyword and
semicolon checks. Covered by `test_validate_select_accepts`.

### Unit tests failed to import on Python 3.9

**Symptom:** `TypeError: unsupported operand type(s) for |: 'type' and 'NoneType'`
when collecting `tests/test_endpoints.py`.

**Diagnosis:** the type hints `asyncpg.Pool | None` and `dict | None` use
syntax added in Python 3.10. The Docker image has a newer Python, so the
service itself ran fine; the host's Anaconda Python is 3.9.

**Fix:** `Optional[...]` instead, which works on 3.9.

## Docker

### backend1 lost its network after sidecar1 restarted

**Diagnosis:** `backend1` runs with `network_mode: "service:sidecar1"`, so
it uses the sidecar's network namespace. A restarted sidecar gets a new
namespace, and the app is still attached to the old one.

**Fix:** restart the app after restarting its sidecar:
`docker compose restart sidecar1 backend1`.

### "failed to connect to the docker API at npipe:////./pipe/dockerDesktopLinuxEngine"

**Diagnosis:** Docker Desktop wasn't running. Start it and wait for the
engine to show as running.

## Windows, PowerShell and git

### Files saved without their leading dot

**Symptom:** `git add .gitignore` failed with `pathspec did not match`;
`git status` listed `gitignore` and `env.example`.

**Fix:** `Rename-Item gitignore .gitignore` and
`Rename-Item env.example .env.example`.

### `error: src refspec main does not match any`

**Diagnosis:** the first commit had failed (because of the file names
above), so there was no `main` branch to push yet. Fixed by committing
successfully first.

### `curl` behaves differently in PowerShell

In Windows PowerShell 5.1, `curl` is an alias for `Invoke-WebRequest`. Use
`curl.exe` to get the real curl. Use `findstr` rather than `Select-String` to
filter its output.

### JSON arguments lose their quotes

PowerShell 5.1 strips the inner double quotes when it passes a JSON string to
a native program like `curl.exe`. The scripts write the JSON body to a temp
file and send it with `--data-binary "@file"`; interactively,
`Invoke-RestMethod -Body '{"sql":"..."}'` avoids the problem.

### Scripts from the zip wouldn't run

Windows marks files extracted from a downloaded zip as untrusted. Run
`Get-ChildItem -Recurse -Filter *.ps1 | Unblock-File` once, or start
scripts with `powershell -ExecutionPolicy Bypass -File <script>`.
