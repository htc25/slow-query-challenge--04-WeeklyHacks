#!/usr/bin/env bash
# Rebuild the challenge database from scratch, apply setup.sql, and check query.sql
# the way a reviewer would. Run from the participants/ directory:
#   bash submissions/arnav020_53644/bench/fresh_verify.sh [file|single_txn|one_string] [--original]
#
# WARNING: runs `docker compose down -v` (deletes the local shoprush volume) and reloads it.
#
# Modes for running setup.sql:
#   file        psql -f setup.sql          (each statement autocommits)
#   single_txn  psql -1 -f setup.sql       (whole file wrapped in one transaction)
#   one_string  psql -c "$(cat setup.sql)" (one multi-statement string, like a driver)
set -u
export MSYS_NO_PATHCONV=1  # Git Bash on Windows: do not rewrite container paths
MODE="${1:-file}"; ORIGINAL="${2:-}"
DIR="$(cd "$(dirname "$0")/.." && pwd)"
PSQL=(docker compose exec -T db psql -h 127.0.0.1 -U htc -d shoprush -X)

docker compose down -v >/dev/null 2>&1
docker compose up -d >/dev/null 2>&1
# The healthcheck turns green while the init scripts are still loading data,
# so wait for the entrypoint's own "init process complete" line instead.
until docker compose logs db 2>&1 | grep -q 'init process complete'; do sleep 2; done
until docker compose exec -T db pg_isready -h 127.0.0.1 -U htc -d shoprush >/dev/null 2>&1; do sleep 1; done
echo "fresh database ready: $("${PSQL[@]}" -Atc 'select count(*) from order_items') order_items rows"

if [ "$ORIGINAL" = "--original" ]; then
  echo "== original query (no setup)"
  { echo '\timing on'; tr -d '\r' < "$DIR/../../challenge/slow_report.sql"; } | "${PSQL[@]}" -q | grep 'Time:'
fi

echo "== setup.sql ($MODE)"
start=$(date +%s)
case "$MODE" in
  file)       tr -d '\r' < "$DIR/setup.sql" | "${PSQL[@]}" -q -f - ;;
  single_txn) tr -d '\r' < "$DIR/setup.sql" | "${PSQL[@]}" -q -1 -f - ;;
  one_string) docker compose exec -T db psql -h 127.0.0.1 -U htc -d shoprush -X -q -c "$(tr -d '\r' < "$DIR/setup.sql")" ;;
esac
echo "   took $(( $(date +%s) - start )) s; indexes: $("${PSQL[@]}" -Atc "select string_agg(indexrelname, ', ') from pg_stat_user_indexes where indexrelname like 'idx_%'")"

echo "== query.sql, first run in a new session"
out="$( { echo '\timing on'; tr -d '\r' < "$DIR/query.sql"; } | "${PSQL[@]}" -q )"
printf '%s\n' "$out" | grep 'Time:'
if [ "$(printf '%s\n' "$out" | grep -v -e '^Time:' -e '^Timing' | sed '/^$/d')" = "$(tr -d '\r' < "$DIR/expected/original_top20.txt" | sed '/^$/d')" ]; then
  echo "   result: byte-identical to the original query's output"
else
  echo "   result: DIFFERENT from the original query's output"; exit 1
fi
for i in 1 2 3; do
  plan="$( { printf 'EXPLAIN (ANALYZE, BUFFERS) '; tr -d '\r' < "$DIR/query.sql"; } | "${PSQL[@]}" -q )"
  echo "== EXPLAIN ANALYZE, new session $i: $(printf '%s\n' "$plan" | grep -m1 -oE 'Buffers: shared [^)]*' | head -1); heap fetches: $(printf '%s\n' "$plan" | grep -oE 'Heap Fetches: [0-9]+' | awk '{s+=$3} END{print s+0}'); $(printf '%s\n' "$plan" | grep -E 'Planning Time|Execution Time' | tr -s ' ' | tr '\n' ' ')"
done
