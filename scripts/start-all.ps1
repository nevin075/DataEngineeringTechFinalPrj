# Start the full stack: Project 2's PostgreSQL and Spark, then this project.
#
#   .\scripts\start-all.ps1
#   .\scripts\start-all.ps1 -Project2Dir "Q:\path\to\data430-project2"
#
# If scripts are blocked, run once:  Set-ExecutionPolicy -Scope CurrentUser RemoteSigned

param(
    # Default assumes DETProj2\data430-project2 sits next to this project's folder.
    [string]$Project2Dir = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'DETProj2\data430-project2')
)

. "$PSScriptRoot\lib.ps1"
Set-Location $Root

# 1. Project 2 infrastructure (only the services this project needs)
if (Test-Path (Join-Path $Project2Dir 'docker-compose.yml')) {
    Write-Host "Starting Project 2 PostgreSQL and Spark in $Project2Dir"
    Push-Location $Project2Dir
    docker compose up -d postgres spark-master spark-worker
    Pop-Location
} else {
    Write-Host "Project 2 folder not found at $Project2Dir; assuming PostgreSQL and Spark are already running."
}

$networks = docker network ls --format '{{.Name}}'
if ($networks -notcontains $Network) {
    Write-Host "Docker network '$Network' does not exist. Start Project 2 first." -ForegroundColor Red
    exit 1
}

# 2. This project: gateway, two sidecars, two backends
Write-Host "Starting the gateway, sidecars and backends"
docker compose up -d --build

# 3. Wait until the gateway sees both instances as healthy
foreach ($port in 15001, 15002) {
    $waited = Wait-Health -SidecarPort $port -State healthy -TimeoutSeconds 90
    if ($waited -ge 0) { Write-Host "  sidecar on port $port healthy after $waited s" -ForegroundColor Green }
    else { Write-Host "  sidecar on port $port NOT healthy after 90 s; check: docker compose logs" -ForegroundColor Yellow }
}

Write-Host ""
Write-Host "Gateway:  http://localhost:10000   (admin http://localhost:9901)"
Write-Host "Sidecars: http://localhost:15001, http://localhost:15002   (admin 9902, 9903)"
docker compose ps
