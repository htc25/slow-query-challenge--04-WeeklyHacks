#!/bin/bash
# Compares the original query against the optimized one for 256 parameter combinations.
# Run from the submission folder after setup.sql:  bash tests/sweep.sh
# Connection: override with PSQL="psql -h localhost -p 5433 -U htc -d shoprush"
PSQL=${PSQL:-"psql -h localhost -p 5433 -U htc -d shoprush"}
n=0; bad=0
for city in Mumbai Delhi Bengaluru Pune Chennai Hyderabad Kolkata Ahmedabad; do
 for cdays in 1 7 30 120; do
  for odate in 2025-10-03 2025-12-31 2025-06-15 2024-01-01; do
   for lim in 20 ALL; do
    v="-v city=$city -v cdays=$cdays -v odate=$odate -v lim=$lim"
    a=$($PSQL -At $v -f tests/original_param.sql | md5sum)
    b=$($PSQL -At $v -f tests/query_param.sql | md5sum)
    n=$((n+1)); [ "$a" != "$b" ] && { bad=$((bad+1)); echo "MISMATCH city=$city cdays=$cdays odate=$odate lim=$lim"; }
done; done; done; done
echo "$n cases, $bad mismatches"
