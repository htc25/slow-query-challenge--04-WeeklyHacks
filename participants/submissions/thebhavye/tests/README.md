# Correctness tests

Run these from the submission folder after `setup.sql`. Set `PSQL` if your connection differs.

- `sweep.sh`: runs the original and optimized queries for 8 cities × 4 customer windows × 4 order cutoff dates × {LIMIT 20, no limit} (256 cases) and compares their outputs with md5. Expected: `256 cases, 0 mismatches`.
- `edge_cases.sql`: inside a transaction that is rolled back, inserts boundary rows and compares full outputs. The rows cover: an order at exactly 2025-10-03 00:00:00, one at 23:59:59.999999 the day before, a delivered order with no items, a customer with no orders, an exact revenue tie, and items that are updated, deleted or moved between orders.
  `psql ... -At -q -f tests/edge_cases.sql && diff edge_original.txt edge_optimized.txt && echo IDENTICAL`
- `original_param.sql` / `query_param.sql`: the two queries with psql variables in place of the literals.
