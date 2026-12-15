# Tests

All of these run against a database where `setup.sql` has been applied.
Examples assume the challenge's docker database:

```bash
PG="-h localhost -p 5433 -U htc -d shoprush"
```

| File | What it proves | Expected |
|---|---|---|
| `sweep.py` | Original query vs `query.sql` for 256 parameter combinations (8 cities x 4 customer windows x 4 day cutoffs x LIMIT 20 / no limit) | `256 cases, 0 mismatches` |
| `dml_suite.sql` | Every kind of write: inserts, status flips, moving orders across the window boundary, changing order and customer ids, moving items between orders, deleting all items of an order, orders for customers that don't exist yet, a rolled-back mass update | runs without error |
| `rollup_check.sql` | Rebuilds `delivered_daily` from scratch and diffs it with the trigger-maintained one | `0` |
| `concurrent_writes.pgbench` | 8 clients writing orders and items at the same time | `0 failed`, then `rollup_check.sql` prints `0` |
| `place_order.pgbench` | Write cost of a normal checkout (1 order + 3 items) | compare with and without `setup.sql` |

```bash
python3 tests/sweep.py ../../challenge/slow_report.sql query.sql $PG
psql $PG -f tests/dml_suite.sql
psql $PG -At -f tests/rollup_check.sql
python3 tests/sweep.py ../../challenge/slow_report.sql query.sql $PG   # again, after the writes
pgbench $PG -n -c 8 -j 2 -T 30 -f tests/concurrent_writes.pgbench
psql $PG -At -f tests/rollup_check.sql
```

`dml_suite.sql` and the pgbench scripts change the data, so run them on a copy.
