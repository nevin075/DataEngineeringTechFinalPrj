# Load test with hey, run from a Docker container on the stack's network, so
# nothing needs to be installed on Windows.
#
#   .\load\run-load-test.ps1                 # all scenarios (~3 minutes)
#   .\load\run-load-test.ps1 -Duration 10s   # shorter runs
#
# Scenarios, all at the same fixed rate (below the gateway's 100 req/s limit,
# so the rate limiter does not distort the numbers):
#   1. app-direct        hey -> app 127.0.0.1:8000           (no proxy)
#   2. sidecar-only      hey -> sidecar1 -> app               (one proxy)
#   3. gateway-2-inst    hey -> gateway -> sidecars -> apps   (two proxies, 2 instances)
#   4. gateway-1-inst    same, with instance 2 stopped        (two proxies, 1 instance)
# Results go to load\results\<timestamp>\ with a summary.csv.

param(
    [string]$Duration = '20s',
    [int]$Concurrency = 10,
    [int]$RatePerWorker = 8,            # 10 workers x 8 = 80 req/s
    [string]$Path = '/api/tables/orders/schema',
    [string]$HeyImage = 'williamyeh/hey'
)

. (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\lib.ps1')
Set-Location $Root

$runId = (Get-Date).ToString('yyyyMMdd-HHmmss')
$outDir = Join-Path $Root "load\results\$runId"
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

function Invoke-Hey {
    # Run one hey scenario. $NetworkArg is a Docker network or "container:<id>".
    param([string]$Name, [string]$NetworkArg, [string]$Url)
    Write-Host "== $Name  ($Url)" -ForegroundColor Cyan
    $output = docker run --rm --network $NetworkArg $HeyImage `
        -z $Duration -c $Concurrency -q $RatePerWorker -H "x-request-id: load-$Name" $Url
    $header = @(
        "# scenario:    $Name",
        "# url:         $Url",
        "# started:     $(Stamp)",
        "# hey options: -z $Duration -c $Concurrency -q $RatePerWorker  (target $($Concurrency * $RatePerWorker) req/s)",
        "# note: PostgreSQL and Spark are shared; compare medians and p95, not single runs.",
        ""
    )
    Write-Utf8 -Path (Join-Path $outDir "$Name.txt") -Lines ($header + $output)
    $text = $output -join "`n"
    $pick = {
        param($pattern)
        $m = [regex]::Match($text, $pattern)
        if ($m.Success) { $m.Groups[1].Value } else { '' }
    }
    $row = [pscustomobject]@{
        scenario   = $Name
        rps        = & $pick 'Requests/sec:\s+([\d.]+)'
        p50_ms     = & $pick '50%+ in ([\d.]+) secs'
        p95_ms     = & $pick '95%+ in ([\d.]+) secs'
        p99_ms     = & $pick '99%+ in ([\d.]+) secs'
        status_200 = & $pick '\[200\]\s+(\d+) responses'
    }
    foreach ($col in 'p50_ms', 'p95_ms', 'p99_ms') {
        if ($row.$col) { $row.$col = [math]::Round([double]$row.$col * 1000, 2) }
    }
    Write-Host (($row | Format-Table -AutoSize | Out-String -Width 200).TrimEnd())
    return $row
}

$sidecar1Id = (docker compose ps -q sidecar1)
if (-not $sidecar1Id) { Write-Host "sidecar1 is not running. Start the stack first." -ForegroundColor Red; exit 1 }

$rows = @()
# 1. Join sidecar1's network namespace to reach the app's loopback port.
$rows += Invoke-Hey -Name 'app-direct' -NetworkArg "container:$sidecar1Id" -Url "http://127.0.0.1:8000$Path"
$rows += Invoke-Hey -Name 'sidecar-only' -NetworkArg $Network -Url "http://sidecar1:15001$Path"
$rows += Invoke-Hey -Name 'gateway-2-inst' -NetworkArg $Network -Url "http://gateway:10000$Path"

Write-Host "Stopping backend2 for the one-instance run"
docker compose stop backend2
$waited = Wait-Health -SidecarPort 15002 -State unhealthy -TimeoutSeconds 30
Write-Host "  instance 2 marked unhealthy after $waited s"
$rows += Invoke-Hey -Name 'gateway-1-inst' -NetworkArg $Network -Url "http://gateway:10000$Path"
docker compose start backend2
$waited = Wait-Health -SidecarPort 15002 -State healthy -TimeoutSeconds 60
Write-Host "  instance 2 healthy again after $waited s"

$csv = Join-Path $outDir 'summary.csv'
Write-Utf8 -Path $csv -Lines ($rows | ConvertTo-Csv -NoTypeInformation)
Write-Host ""
Write-Host "Summary (latency in ms), saved to $csv" -ForegroundColor Green
Write-Host (($rows | Format-Table -AutoSize | Out-String -Width 200).TrimEnd())
