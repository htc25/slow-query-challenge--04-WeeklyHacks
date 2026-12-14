#!/usr/bin/env bash
# Differential test: original query vs optimized query on adversarial data.
#
# Run from the participants/ directory with the challenge database up:
#   bash submissions/arnav020_53644/tests/difftest.sh [path/to/query.sql]
#
# For every scenario x seed x {LIMIT 20, no LIMIT}, one psql session does:
#   BEGIN; <adversarial fixtures>; <original>; <candidate>; ROLLBACK;
# and the two result sets must be byte-identical (values, NULLs, numeric scale,
# column names, row order). Nothing is ever committed.
set -u
export MSYS_NO_PATHCONV=1  # Git Bash on Windows: do not rewrite container paths
DIR="$(cd "$(dirname "$0")" && pwd)"
CAND="${1:-$DIR/../query.sql}"
ORIG="$DIR/../../../challenge/slow_report.sql"
PSQL=(docker compose exec -T db psql -U htc -d shoprush -X -q -v ON_ERROR_STOP=1)

strip_limit() {  # remove the final LIMIT 20 (both layouts used in the two files)
  tr -d '\r' | sed -E 's/^[[:space:]]*LIMIT[[:space:]]*$//; s/^[[:space:]]*20;[[:space:]]*$/;/; s/LIMIT[[:space:]]+20;/;/'
}

pass=0; fail=0
for mode in limit20 nolimit; do
  if [ "$mode" = limit20 ]; then
    orig_sql="$(tr -d '\r' < "$ORIG")"; cand_sql="$(tr -d '\r' < "$CAND")"
  else
    orig_sql="$(strip_limit < "$ORIG")"; cand_sql="$(strip_limit < "$CAND")"
  fi
  for scenario in 1 2 3; do
    for seed in 0.11 0.37 0.73; do
      out="$(
        {
          echo "\\set seed $seed"
          echo "\\set scenario $scenario"
          echo "BEGIN;"
          tr -d '\r' < "$DIR/fixtures.sql"
          echo "\\echo ===ORIGINAL==="
          printf '%s\n' "$orig_sql"
          echo "\\echo ===CANDIDATE==="
          printf '%s\n' "$cand_sql"
          echo "ROLLBACK;"
        } | "${PSQL[@]}" 2>&1
      )"
      a="$(printf '%s\n' "$out" | sed -n '/^===ORIGINAL===$/,/^===CANDIDATE===$/p' | sed '1d;$d')"
      b="$(printf '%s\n' "$out" | sed -n '/^===CANDIDATE===$/,$p' | sed '1d')"
      rows="$(printf '%s\n' "$a" | grep -E '^\([0-9]+ rows?\)$')"
      if [ -n "$a" ] && [ "$a" = "$b" ]; then
        pass=$((pass+1)); printf '%-8s scenario=%s seed=%s  identical  %s\n' "$mode" "$scenario" "$seed" "$rows"
      else
        fail=$((fail+1)); printf '%-8s scenario=%s seed=%s  MISMATCH\n' "$mode" "$scenario" "$seed"
        diff <(printf '%s\n' "$a") <(printf '%s\n' "$b") | head -6
      fi
    done
  done
done
echo "difftest: $pass identical, $fail mismatched"
[ "$fail" -eq 0 ]
