#!/usr/bin/env bash
# Read-only snapshot. Run on the deployed host during representative load.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
compose=(docker compose --project-directory "$SCRIPT_DIR/backend" -f "$SCRIPT_DIR/backend/docker-compose.yml")

"${compose[@]}" ps
mapfile -t containers < <("${compose[@]}" ps -q)
if (( ${#containers[@]} )); then
  docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.BlockIO}}\t{{.PIDs}}' "${containers[@]}"
  docker inspect --format '{{.Name}} restarts={{.RestartCount}} memoryLimit={{.HostConfig.Memory}} nanoCpus={{.HostConfig.NanoCpus}} oomKilled={{.State.OOMKilled}} logDriver={{.HostConfig.LogConfig.Type}}' "${containers[@]}"
fi
"${compose[@]}" exec -T postgres sh -c 'exec psql -X -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' <<'SQL'
BEGIN READ ONLY;
SET LOCAL statement_timeout = '10s';
SHOW max_connections;
SHOW superuser_reserved_connections;
SELECT datname, application_name, state, wait_event_type, COUNT(*) AS connections
FROM pg_stat_activity GROUP BY 1,2,3,4 ORDER BY connections DESC;
SELECT datname, numbackends, xact_commit, xact_rollback, blks_read, blks_hit,
       temp_files, temp_bytes, deadlocks, stats_reset
FROM pg_stat_database WHERE datname = current_database();
ROLLBACK;
SQL
for section in memory persistence stats; do
  "${compose[@]}" exec -T redis redis-cli INFO "$section"
done
