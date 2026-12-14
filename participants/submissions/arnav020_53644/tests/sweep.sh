#!/usr/bin/env bash
# Parameter sweep: original query vs optimized query for every combination of
#   city            11 values: the 8 real cities, 'mumbai', 'Mumbai ' (look-alikes) and one with no customers
#   customer window  7 values: 0 days .. 10 years           (INTERVAL '30 days' in the original)
#   order window     7 values: -1 .. 1000 days              (DATE '2026-01-01' - 90 in the original)
#   limit            3 values: 20, 1, ALL
# = 1,617 cases per dataset, on 4 datasets: the challenge data as shipped, and the challenge
# data plus each of the 3 adversarial fixture scenarios from fixtures.sql (rolled back).
#
# Run from the participants/ directory with the challenge database up (setup.sql applied or not):
#   bash submissions/arnav020_53644/tests/sweep.sh [path/to/query.sql] [base|all]
#
# The shipped files themselves are tested: their four literals are rewritten into psql variables,
# and the script refuses to run if any literal is missing, so it can never quietly sweep a fixed query.
# Each dataset runs in one psql session; nothing is ever committed.
set -u
export MSYS_NO_PATHCONV=1  # Git Bash on Windows: do not rewrite container paths
DIR="$(cd "$(dirname "$0")" && pwd)"
CAND="${1:-$DIR/../query.sql}"
WHICH="${2:-all}"
ORIG="$DIR/../../../challenge/slow_report.sql"
PSQL=(docker compose exec -T db psql -U htc -d shoprush -X -q -A -v ON_ERROR_STOP=1)

parameterize() {  # $1 = file; prints the query with :'city', :'cint', :odays and :lim in place of the literals
  local sql
  sql="$(tr -d '\r' < "$1" | sed -E \
    -e "s/'Mumbai'/:'city'/g" \
    -e "s/INTERVAL '30 days'/INTERVAL :'cint'/g" \
    -e "s/DATE '2026-01-01' - 90/DATE '2026-01-01' - :odays/g" \
    -e 's/^([[:space:]]*)20;[[:space:]]*$/\1:lim;/' \
    -e 's/LIMIT[[:space:]]+20;/LIMIT :lim;/')"
  for v in ":'city'" ":'cint'" ":odays" ":lim;"; do
    if ! grep -qF -- "$v" <<<"$sql"; then echo "sweep: $1 has no literal for $v, refusing to run" >&2; exit 2; fi
  done
  printf '%s\n' "$sql"
}
orig_sql="$(parameterize "$ORIG")" || exit 2
cand_sql="$(parameterize "$CAND")" || exit 2

cities=("Mumbai" "Delhi" "Bengaluru" "Pune" "Chennai" "Hyderabad" "Kolkata" "Ahmedabad" "mumbai" "Mumbai " "Atlantis")
cints=("0 days" "1 day" "7 days" "30 days" "90 days" "1 year" "10 years")
odays=(-1 0 1 30 90 365 1000)
lims=(20 1 ALL)

cases() {  # the per-case psql script: set variables, run original, run candidate
  local n=0 c i o l
  for c in "${cities[@]}"; do for i in "${cints[@]}"; do for o in "${odays[@]}"; do for l in "${lims[@]}"; do
    n=$((n+1))
    printf "\\\\set city '%s'\n\\\\set cint '%s'\n\\\\set odays %s\n\\\\set lim %s\n" "$c" "$i" "$o" "$l"
    printf '\\echo @@CASE %s O city=[%s] customers since=[%s] orders since=[%s days] limit=%s\n' "$n" "$c" "$i" "$o" "$l"
    printf '%s\n' "$orig_sql"
    printf '\\echo @@CASE %s C\n' "$n"
    printf '%s\n' "$cand_sql"
  done; done; done; done
}

# awk: collect each case's original and candidate output, compare them byte for byte.
compare='
  /^@@CASE / { key = $2 SUBSEP $3; if ($3 == "O") { label[$2] = substr($0, index($0, "city=")); order[++n] = $2 } ; next }
  { out[key] = out[key] $0 "\n" }
  END {
    bad = 0; empty = 0; nulls = 0
    for (k = 1; k <= n; k++) {
      id = order[k]; o = out[id, "O"]; c = out[id, "C"]
      if (o != c) { bad++; if (bad <= 5) printf "  MISMATCH case %s: %s\n", id, label[id] }
      if (o ~ /\(0 rows\)/) empty++
      if (o ~ /\|\n/) nulls++
    }
    printf "%s: %d cases, %d identical, %d mismatched (%d with no rows, %d with NULL revenue in the output)\n", ds, n, n - bad, bad, empty, nulls
    exit (bad > 0 || n == 0)
  }'

total_bad=0
datasets=(base); [ "$WHICH" = all ] && datasets+=(fixtures1 fixtures2 fixtures3)
for ds in "${datasets[@]}"; do
  out="$(
    {
      echo "BEGIN;"
      if [ "$ds" != base ]; then
        echo "\\set seed 0.37"; echo "\\set scenario ${ds#fixtures}"
        tr -d '\r' < "$DIR/fixtures.sql"
      fi
      cases
      echo "ROLLBACK;"
    } | "${PSQL[@]}" 2>&1
  )" || { echo "$ds: psql failed:"; printf '%s\n' "$out" | tail -5; total_bad=$((total_bad+1)); continue; }
  printf '%s\n' "$out" | awk -v ds="$ds" "$compare" || total_bad=$((total_bad+1))
done
[ "$total_bad" -eq 0 ] && echo "sweep: all datasets identical" || { echo "sweep: FAILED on $total_bad dataset(s)"; exit 1; }
