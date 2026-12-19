#!/usr/bin/env bash
# Stop this project's containers (macOS / Linux / Git Bash). Windows: use stop-all.ps1.
set -euo pipefail
cd "$(dirname "$0")/.."
docker compose down
