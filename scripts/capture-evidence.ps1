# Run every demonstration scenario and save the evidence the report needs.
#
#   .\scripts\capture-evidence.ps1          (stack must be running, ~3 minutes)
#
# Every scenario sends its requests with its own x-request-id, so the matching
# access log lines can be pulled from all three proxies afterwards.
#
# Output:
#   evidence\access-logs\NN-<scenario>.log    commands, responses, log lines
#   evidence\clusters-output\*.txt            /clusters: healthy, unhealthy, recovered
#   evidence\admin\<proxy>\*                  the five admin pages, for each proxy
#   evidence\prometheus\<proxy>.txt           /stats/prometheus
#   evidence\stats-counters.txt               the Section 9.2 counters, before and after
#   evidence\sidecar-proofs.txt               the four Section 8.3 proofs
#
# It stops and restarts backend1, backend2 and sidecar2 along the way and
# leaves everything running at the end.

param([string]$HeyImage = 'williamyeh/hey')

. "$PSScriptRoot\lib.ps1"
Set-Location $Root

$Evidence = Join-Path $Root 'evidence'
$Logs = Join-Path $Evidence 'access-logs'
$ClustersDir = Join-Path $Evidence 'clusters-output'
$Gateway = 'http://localhost:10000'
$Body = Join-Path $env:TEMP 'evidence-body.json'
$Scenarios = [System.Collections.ArrayList]@()
$StartedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

function Add-Scenario {
    # Remember a scenario so its log lines can be collected at the end.
    param([string]$File, [string]$Title, [string]$IdPattern, [object[]]$Notes)
    [void]$Scenarios.Add([pscustomobject]@{ File = $File; Title = $Title; IdPattern = $IdPattern; Notes = $Notes })
}

function Invoke-Request {
    # One request with curl.exe; returns its status line and key headers.
    param([string]$Id, [string]$Url, [string]$Method = 'GET', [string]$Json = '')
    $curlArgs = @('-s', '-i', '--max-time', '30', '-H', "x-request-id: $Id")
    if ($Method -ne 'GET') { $curlArgs += @('-X', $Method) }
    if ($Json) {
        # A file avoids PowerShell 5.1 mangling the quotes in a JSON argument.
        Write-Utf8 -Path $Body -Lines @($Json)
        $curlArgs += @('-H', 'Content-Type: application/json', '--data-binary', "@$Body")
    }
    $started = Get-Date
    $raw = & curl.exe @curlArgs $Url
    $seconds = [math]::Round(((Get-Date) - $started).TotalSeconds, 2)
    $keep = $raw | Where-Object { $_ -match '^(HTTP/|x-backend-instance|x-envoy-attempt-count|x-local-rate-limit|content-type)' -or $_ -match '^\{' }
    return @("> $Method $Url   (x-request-id: $Id, took $seconds s)") + ($keep | ForEach-Object { "  $_" })
}

function Get-Counters {
    # The Section 9.2 counters from the gateway.
    $names = 'cluster.backend_cluster.upstream_rq_total', 'cluster.backend_cluster.upstream_rq_retry',
        'cluster.backend_cluster.upstream_rq_pending_overflow', 'cluster.backend_cluster.upstream_rq_timeout',
        'cluster.backend_cluster.health_check.failure', 'http.edge_http.downstream_rq_total',
        'edge_rate_limiter.http_local_rate_limit.rate_limited'
    $stats = Get-AdminPage -Port 9901 -Page '/stats'
    $result = [ordered]@{}
    foreach ($name in $names) {
        $line = $stats | Where-Object { $_ -like "${name}: *" } | Select-Object -First 1
        $result[$name] = if ($line) { [int64](($line -split ': ')[1]) } else { 0 }
    }
    return $result
}

function Save-Clusters {
    param([string]$Name, [string]$Note)
    $lines = Get-AdminPage -Port 9901 -Page '/clusters' |
        Where-Object { $_ -match '^backend_cluster::' -and $_ -match '::(hostname|health_flags|cx_active|rq_active|rq_success|rq_error|rq_total|success_rate)::' }
    Write-Utf8 -Path (Join-Path $ClustersDir "$Name.txt") -Lines (@("# $Note", "# captured $(Stamp)", '') + $lines)
}

Write-Host "Checking that both instances are healthy..."
foreach ($port in 15001, 15002) {
    if ((Wait-Health -SidecarPort $port -State healthy -TimeoutSeconds 60) -lt 0) {
        Write-Host "Sidecar on port $port is not healthy. Run .\scripts\start-all.ps1 first." -ForegroundColor Red
        exit 1
    }
}
$countersBefore = Get-Counters
Save-Clusters -Name '01-healthy' -Note 'Both instances healthy before the scenarios'

# ---------------------------------------------------------------- 1. admin pages
Write-Host "Saving admin pages for all three proxies"
foreach ($proxy in $Admin.Keys) {
    $port = $Admin[$proxy]
    $dir = Join-Path $Evidence "admin\$proxy"
    Write-Utf8 -Path (Join-Path $dir 'server_info.json') -Lines (Get-AdminPage -Port $port -Page '/server_info')
    Write-Utf8 -Path (Join-Path $dir 'listeners.txt') -Lines (Get-AdminPage -Port $port -Page '/listeners')
    Write-Utf8 -Path (Join-Path $dir 'clusters.txt') -Lines (Get-AdminPage -Port $port -Page '/clusters')
    Write-Utf8 -Path (Join-Path $dir 'stats-upstream_rq.txt') -Lines (Get-AdminPage -Port $port -Page '/stats?filter=upstream_rq')
    Write-Utf8 -Path (Join-Path $dir 'config_dump.json') -Lines (Get-AdminPage -Port $port -Page '/config_dump')
    Write-Utf8 -Path (Join-Path $Evidence "prometheus\$proxy.txt") -Lines (Get-AdminPage -Port $port -Page '/stats/prometheus')
}

# ---------------------------------------------------------------- 2. simple scenarios
Write-Host "Running request scenarios"
$out = Invoke-Request -Id 'evidence-success' -Url "$Gateway/api/tables/customers/schema"
Add-Scenario '02-successful-request' 'Successful request through gateway and sidecar' 'evidence-success' $out

$out = Invoke-Request -Id 'evidence-query' -Url "$Gateway/api/query" -Method POST -Json '{"sql":"SELECT customer_type, count(*) AS customers FROM customers GROUP BY customer_type ORDER BY 2 DESC"}'
Add-Scenario '03-query' 'Read-only SQL query through both proxies' 'evidence-query' $out

$out = Invoke-Request -Id 'evidence-retry' -Url "$Gateway/api/fail?code=503"
Add-Scenario '04-retried-request' 'Retried request: 503 retried 3 times, flag URX (retry limit exceeded)' 'evidence-retry' $out

$out = Invoke-Request -Id 'evidence-rejected-query' -Url "$Gateway/api/query" -Method POST -Json '{"sql":"DROP TABLE orders"}'
Add-Scenario '05-rejected-query-not-retried' 'Rejected query: 400 is a client error, so it is not retried (1 attempt)' 'evidence-rejected-query' $out

$out = Invoke-Request -Id 'evidence-timeout' -Url "$Gateway/api/slow?seconds=20"
Add-Scenario '06-gateway-timeout' 'Gateway timeout: 3 tries x 5 s per-try timeout, then 504 at 15 s, flag UT' 'evidence-timeout' $out

$out = Invoke-Request -Id 'evidence-no-route' -Url "$Gateway/no-such-path"
Add-Scenario '07-no-route' 'No route: Envoy answers 404 itself, flag NR, no backend involved' 'evidence-no-route' $out

$out = Invoke-Request -Id 'evidence-maintenance' -Url "$Gateway/maintenance"
Add-Scenario '08-maintenance-direct-response' 'Bonus: direct_response maintenance page, no backend involved' 'evidence-maintenance' $out

# ---------------------------------------------------------------- 3. load balancing
$out = @()
$counts = @{}
foreach ($i in 1..10) {
    $lines = Invoke-Request -Id "evidence-lb-$i" -Url "$Gateway/api/tables"
    $instance = ($lines | Where-Object { $_ -match 'x-backend-instance' }) -replace '.*x-backend-instance:\s*', ''
    $counts[$instance.Trim()] = 1 + [int]$counts[$instance.Trim()]
    $out += "request $i -> $($instance.Trim())"
}
$out += ''
$out += ($counts.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name): $($_.Value) of 10" })
Add-Scenario '09-load-balancing' 'Round-robin load balancing across two instances (X-Backend-Instance)' 'evidence-lb-' $out

# ---------------------------------------------------------------- 4. job routing
$out = @()
foreach ($i in 1..4) {
    $lines = Invoke-Request -Id "evidence-job-submit-$i" -Url "$Gateway/api/spark/jobs" -Method POST -Json '{"job_type":"sum_range","size":1000000}'
    $json = $lines | Where-Object { $_ -match '"job_id"' } | Select-Object -First 1
    $jobId = ([regex]::Match($json, '"job_id":"([^"]+)"')).Groups[1].Value
    $out += "submitted $jobId"
}
Start-Sleep -Seconds 20
foreach ($jobId in ($out -replace 'submitted ', '')) {
    $out += Invoke-Request -Id "evidence-job-status-$jobId" -Url "$Gateway/api/spark/jobs/$jobId"
}
Add-Scenario '10-spark-job-routing' 'Spark jobs: status lookups routed to the instance that owns each job' 'evidence-job-' $out

# ---------------------------------------------------------------- 5. rate limiter
Write-Host "Rate limiter: 500 requests, 50 concurrent"
Start-Sleep -Seconds 2
$hey = docker run --rm --network $Network $HeyImage -n 500 -c 50 -H 'x-request-id: evidence-rate-limit' 'http://gateway:10000/api/tables'
Add-Scenario '11-rate-limited' 'Rate limiter: token bucket of 100/s, excess requests get 429 (flag RL)' 'evidence-rate-limit' (@('> hey -n 500 -c 50 http://gateway:10000/api/tables') + $hey)

# ---------------------------------------------------------------- 6. circuit breaker
Write-Host "Circuit breaker: 100 slow requests at once"
Start-Sleep -Seconds 2
$hey = docker run --rm --network $Network $HeyImage -n 100 -c 100 -H 'x-request-id: evidence-circuit-breaker' 'http://gateway:10000/api/slow?seconds=3'
Add-Scenario '12-circuit-breaker' 'Circuit breaker: max_connections 50 + max_pending_requests 25; overflow gets 503 at once (flag UO)' 'evidence-circuit-breaker' (@('> hey -n 100 -c 100 "http://gateway:10000/api/slow?seconds=3"') + $hey)

# ---------------------------------------------------------------- 7. failover
Write-Host "Failover: stopping sidecar2 while sending traffic"
docker compose stop sidecar2
$out = @('> docker compose stop sidecar2   (instance 2 unreachable)')
foreach ($i in 1..20) {
    $lines = Invoke-Request -Id "evidence-failover-$i" -Url "$Gateway/api/tables"
    $out += ($lines | Select-Object -First 2)
}
Add-Scenario '13-failover' 'Instance 2 killed: clients still get 200; a request that reaches the dead instance is retried on instance 1 (attempts 2)' 'evidence-failover-' $out
docker compose start sidecar2
docker compose restart backend2

# ---------------------------------------------------------------- 8. dead backend
Write-Host "Dead backend: stopping both apps, sidecars stay up"
foreach ($port in 15001, 15002) { [void](Wait-Health -SidecarPort $port -State healthy -TimeoutSeconds 60) }
docker compose stop backend1 backend2
$t1 = Wait-Health -SidecarPort 15001 -State unhealthy -TimeoutSeconds 60
$t2 = Wait-Health -SidecarPort 15002 -State unhealthy -TimeoutSeconds 60
# The admin page shows the new flags a moment before Envoy's worker threads
# stop routing to the hosts; without this pause the request can slip through.
Start-Sleep -Seconds 2
Save-Clusters -Name '02-unhealthy' -Note "Both apps stopped, sidecars running: instance 1 unhealthy after $t1 s, instance 2 after $t2 s"
$out = @("> docker compose stop backend1 backend2   (unhealthy after $t1 s / $t2 s)")
$out += Invoke-Request -Id 'evidence-dead-backend' -Url "$Gateway/api/tables"
$out += Invoke-Request -Id 'evidence-dead-sidecar-only' -Url 'http://localhost:15001/api/tables'
Add-Scenario '14-dead-backend' 'Dead backend: gateway 503 with flag UH (no healthy upstream); sidecar 503 with flag UF (connection refused)' 'evidence-dead-' $out

docker compose start backend1 backend2
$r1 = Wait-Health -SidecarPort 15001 -State healthy -TimeoutSeconds 90
$r2 = Wait-Health -SidecarPort 15002 -State healthy -TimeoutSeconds 90
Save-Clusters -Name '03-recovered' -Note "Apps restarted: instance 1 healthy after $r1 s, instance 2 after $r2 s"

# ---------------------------------------------------------------- 9. sidecar proofs
Write-Host "Section 8.3 sidecar proofs"
$proof = @('# Section 8.3: proving the sidecar is in the path', "# captured $(Stamp)", '')
$proof += '## Proof 1: through both proxies (gateway :10000)'
$proof += Invoke-Request -Id 'evidence-proof1' -Url "$Gateway/api/tables"
$proof += ''
$proof += '## Proof 2: through the sidecar only (:15001)'
$proof += Invoke-Request -Id 'evidence-proof2' -Url 'http://localhost:15001/api/tables'
$proof += ''
$proof += '## Proof 3: the app port is unreachable from outside (bound to 127.0.0.1 inside the container, not published)'
$lan = $null
try {
    $lan = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop |
        Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
        Select-Object -First 1).IPAddress
} catch { }
foreach ($target in @($lan, 'localhost') | Where-Object { $_ }) {
    $code = & curl.exe -s -o NUL -w '%{http_code}' --max-time 3 "http://${target}:8000/api/tables"
    $proof += "> curl http://${target}:8000/api/tables  ->  HTTP code $code (000 = could not connect)"
}
$proof += ''
$proof += '## Proof 4: app stopped, sidecar running -> gateway 503, /clusters unhealthy'
$proof += "See access-logs\14-dead-backend.log and clusters-output\02-unhealthy.txt / 03-recovered.txt."
$proof += "Unhealthy after $t1 s (instance 1) and $t2 s (instance 2); healthy again after $r1 s and $r2 s."
Write-Utf8 -Path (Join-Path $Evidence 'sidecar-proofs.txt') -Lines $proof

# ---------------------------------------------------------------- 10. counters and logs
$countersAfter = Get-Counters
$table = @('# Section 9.2 counters on the gateway, before and after capture-evidence.ps1', "# captured $(Stamp)", '',
    ('{0,-56} {1,10} {2,10} {3,8}' -f 'counter', 'before', 'after', 'change'))
foreach ($name in $countersAfter.Keys) {
    $table += ('{0,-56} {1,10} {2,10} {3,8}' -f $name, $countersBefore[$name], $countersAfter[$name], ($countersAfter[$name] - $countersBefore[$name]))
}
Write-Utf8 -Path (Join-Path $Evidence 'stats-counters.txt') -Lines $table

Write-Host "Collecting access log lines (waiting for Envoy to flush its logs)"
Start-Sleep -Seconds 8
$allLogs = docker compose logs --no-color --since $StartedAt gateway sidecar1 sidecar2
Write-Utf8 -Path (Join-Path $Logs 'all-proxies-raw.log') -Lines $allLogs

foreach ($s in $Scenarios) {
    $matching = $allLogs | Where-Object { $_ -like "*$($s.IdPattern)*" }
    if ($s.IdPattern -in 'evidence-rate-limit', 'evidence-circuit-breaker') {
        # Hundreds of lines: keep a summary by proxy, status and flag, plus samples.
        $summary = $matching | ForEach-Object {
            $proxy = ($_ -split '\|')[0].Trim()
            $code = ([regex]::Match($_, '"response_code":(\d+)')).Groups[1].Value
            $flag = ([regex]::Match($_, '"response_flags":"([^"]*)"')).Groups[1].Value
            "$proxy  status=$code  flags=$flag"
        } | Group-Object | Sort-Object Count -Descending | ForEach-Object { '{0,5} x {1}' -f $_.Count, $_.Name }
        $samples = $matching | Group-Object { ([regex]::Match($_, '"response_flags":"([^"]*)"')).Groups[1].Value } |
            ForEach-Object { $_.Group | Select-Object -First 1 }
        $logPart = @('## log line counts', '') + $summary + @('', '## one sample line per response flag', '') + $samples
    } else {
        $logPart = @('## access log lines (gateway and sidecars)', '') + $matching
    }
    $content = @("# $($s.Title)", "# captured $(Stamp)", '', '## requests and responses', '') + $s.Notes + @('') + $logPart
    Write-Utf8 -Path (Join-Path $Logs "$($s.File).log") -Lines $content
}

Write-Host ""
Write-Host "Evidence saved under $Evidence" -ForegroundColor Green
Get-Content (Join-Path $Evidence 'stats-counters.txt')
