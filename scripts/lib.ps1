# Helpers shared by the scripts in this folder. Dot-source it:  . "$PSScriptRoot\lib.ps1"
# Written for Windows PowerShell 5.1 (also runs on PowerShell 7).

$Root = Split-Path -Parent $PSScriptRoot
$Admin = @{ gateway = 9901; sidecar1 = 9902; sidecar2 = 9903 }
$Network = 'data430-project2_default'

function Write-Utf8 {
    # Write text as UTF-8 without a BOM (Out-File in 5.1 writes UTF-16).
    param([string]$Path, [object[]]$Lines)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $text = ($Lines | ForEach-Object { "$_" }) -join "`n"
    [System.IO.File]::WriteAllText($Path, $text + "`n", (New-Object System.Text.UTF8Encoding $false))
}

function Get-AdminPage {
    # Fetch one page from a proxy's admin interface.
    param([int]$Port, [string]$Page)
    & curl.exe -s --max-time 5 "http://localhost:$Port$Page"
}

function Get-HealthFlag {
    # Health flag of one endpoint in backend_cluster ('' if the host is gone).
    param([int]$SidecarPort)
    $line = Get-AdminPage -Port 9901 -Page '/clusters' |
        Where-Object { $_ -like "backend_cluster::*:$($SidecarPort)::health_flags::*" }
    if ($line) { return ($line -split '::')[-1] }
    return ''
}

function Wait-Health {
    # Wait until an endpoint reaches 'healthy' or 'unhealthy'. Returns seconds waited, or -1.
    param([int]$SidecarPort, [ValidateSet('healthy', 'unhealthy')][string]$State, [int]$TimeoutSeconds = 60)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        $flag = Get-HealthFlag -SidecarPort $SidecarPort
        if ($State -eq 'healthy' -and $flag -eq 'healthy') { return [math]::Round($watch.Elapsed.TotalSeconds, 1) }
        if ($State -eq 'unhealthy' -and $flag -ne 'healthy') { return [math]::Round($watch.Elapsed.TotalSeconds, 1) }
        Start-Sleep -Milliseconds 500
    }
    return -1
}

function Stamp { (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz') }
