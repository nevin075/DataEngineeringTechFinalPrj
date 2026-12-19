#!/usr/bin/env bash
# Start the full stack (macOS / Linux / Git Bash). Windows: use start-all.ps1.
#   PROJECT2_DIR=/path/to/data430-project2 ./scripts/start-all.sh
set -euo pipefail
cd "$(dirname "$0")/.."
PROJECT2_DIR="${PROJECT2_DIR:-../DETProj2/data430-project2}"

if [ -f "$PROJECT2_DIR/docker-compose.yml" ]; then
  (cd "$PROJECT2_DIR" && docker compose up -d postgres spark-master spark-worker)
fi
docker network inspect data430-project2_default >/dev/null 2>&1 || {
  echo "Network data430-project2_default missing: start Project 2 first." >&2; exit 1; }

docker compose up -d --build
for port in 15001 15002; do
  for _ in $(seq 1 90); do
    curl -s http://localhost:9901/clusters | grep -q "backend_cluster::.*:$port::health_flags::healthy" && { echo "sidecar :$port healthy"; break; }
    sleep 1
  done
done
docker compose ps
