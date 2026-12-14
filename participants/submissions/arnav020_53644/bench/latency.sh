#!/usr/bin/env bash
# Latency of query.sql measured with pgbench inside the db container (no client install needed).
# Run from participants/ after setup.sql has been applied:
#   bash submissions/arnav020_53644/bench/latency.sh [rounds]
# Per round: warm latency (one connection, 3 s of back-to-back runs) and
# new-connection latency (-C: connect, run once, disconnect; 150 times), minus the
# cost of connecting alone, so "new-session extra" is what the query adds to a fresh psql.
set -u
export MSYS_NO_PATHCONV=1  # Git Bash on Windows: do not rewrite container paths
R="${1:-5}"
DIR="$(cd "$(dirname "$0")/.." && pwd)"
tr -d '\r' < "$DIR/query.sql" | docker compose exec -T db sh -c 'cat > /tmp/q.sql; echo "SELECT 1;" > /tmp/one.sql'
pgb() { docker compose exec -T db pgbench -U htc -n "$@" shoprush 2>/dev/null | grep -oE 'latency average = [0-9.]+' | grep -oE '[0-9.]+$'; }
for r in $(seq 1 "$R"); do
  w=$(pgb -f /tmp/q.sql -T 3); c=$(pgb -C -f /tmp/q.sql -t 150); one=$(pgb -C -f /tmp/one.sql -t 150)
  echo "round $r: warm=${w} ms  new-session total=${c} ms  connect-only=${one} ms  new-session extra=$(awk -v a="$c" -v b="$one" 'BEGIN{printf "%.3f", a-b}') ms"
done
