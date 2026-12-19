# Stop this project's containers. Add -Project2 to stop Project 2 as well.
#
#   .\scripts\stop-all.ps1
#   .\scripts\stop-all.ps1 -Project2

param(
    [switch]$Project2,
    [string]$Project2Dir = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'DETProj2\data430-project2')
)

. "$PSScriptRoot\lib.ps1"
Set-Location $Root

docker compose down

if ($Project2) {
    Push-Location $Project2Dir
    docker compose stop
    Pop-Location
}
