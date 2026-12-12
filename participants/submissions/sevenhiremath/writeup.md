# ShopRush Slow Query Optimization

## Bottleneck Analysis

On a freshly initialized PostgreSQL 16.16 instance (`shared_buffers = 256MB`, `work_mem = 16MB`) with only primary-key indexes, the original query in `participants/challenge/slow_report.sql` ran in **27,010.852 ms** median (range **26,916.362â€“27,480.840 ms** across 3 runs with `EXPLAIN (ANALYZE, TIMING OFF, BUFFERS)`) and **42,265.123 ms** with per-node `EXPLAIN ANALYZE` timing enabled.

The original execution plan ([plans/original_explain_analyze.txt](plans/original_explain_analyze.txt)) shows why:

1. A sequential scan on `customers` (`100,000` rows) filters down to **378** qualifying Mumbai customers created on or after `2025-12-02 00:00:00`.
2. For each of those 378 customers, the correlated `revenue` subquery runs a full sequential scan of `orders` (`1,000,000` rows Ã— 378 loops = `2,693,250` buffer hits). For the **154** customers with at least one qualifying order, it also runs a full sequential scan of `order_items` (`2,500,000` rows Ã— 154 loops = `385,000,000` rows scanned, `2,452,296` buffer accesses).
3. After sorting for the top 20, the correlated `delivered_orders` subquery executes 20 more sequential scans of `orders` (`142,500` buffer hits).
4. Wrapping `o.created_at` in `DATE(o.created_at)` prevents direct timestamp range lookups. Total baseline buffer traffic is **5,289,171** 8 KiB blocks (`2,866,597` hits + `2,422,574` reads).

Out of `1,000,000` orders and `2,500,000` order items, only **276 delivered orders** and **711 order items** actually belong to the 378 qualifying customers (`224` of whom have zero qualifying orders).

## Index Design (`setup.sql`)

Three partial and covering B-tree indexes eliminate all sequential scans:

- `idx_customers_mumbai_recent` on `customers (id) INCLUDE (name, city) WHERE city = 'Mumbai' AND created_at >= TIMESTAMP '2026-01-01' - INTERVAL '30 days'` (`40 KiB` / `40,960` bytes): indexes only the 378 qualifying rows in `id` order while covering `name` and `city`.
- `idx_orders_delivered_recent` on `orders (customer_id, id) WHERE status = 'delivered' AND created_at >= (DATE '2026-01-01' - 90)::timestamp` (`1,904 KiB` / `1,949,696` bytes): narrows `orders` to the `86,286` recent delivered orders and returns `o.id` directly.
- `idx_order_items_order_cover` on `order_items (order_id) INCLUDE (quantity, unit_price)` (`75.18 MiB` / `78,831,616` bytes): covers `SUM(oi.quantity * oi.unit_price)` without reading `order_items` heap pages.

`setup.sql` runs `ANALYZE` rather than `VACUUM ANALYZE` because `VACUUM` fails if an evaluation runner wraps `setup.sql` in a transaction block. Running `setup.sql` takes **1,005.8â€“1,075.9 ms** on fresh databases and adds **80,822,272 bytes** (`77.08 MiB`) of non-PK index storage.

## Query Rewrite (`query.sql`)

1. **Sargable timestamp predicate:** `DATE(o.created_at) >= DATE '2026-01-01' - 90` becomes `o.created_at >= (DATE '2026-01-01' - 90)::timestamp` (`2025-10-03 00:00:00`). Because `o.created_at` is `timestamp without time zone`, this is exact and timezone-independent.
2. **Single-pass `CROSS JOIN LATERAL`:** Computing both aggregates inside one lateral subquery avoids the 20 extra `orders` lookups from the second correlated subquery.
3. **Correctness preservation:** `LEFT JOIN order_items` retains delivered orders that have zero items, `COUNT(DISTINCT o.id)` avoids inflating order counts across multi-item orders, and an ungrouped aggregate always returns one row (`0` count and `NULL` revenue when a customer has no qualifying orders). Exact `numeric` arithmetic and `ORDER BY s.revenue DESC NULLS LAST, c.id LIMIT 20` are preserved.

## Execution Plans & Benchmark Results

Full `EXPLAIN (ANALYZE, BUFFERS, VERBOSE, SETTINGS)` plans are included in [plans/original_explain_analyze.txt](plans/original_explain_analyze.txt) and [plans/optimized_explain_analyze.txt](plans/optimized_explain_analyze.txt). In the steady-state optimized plan, all three table accesses execute as zero-heap-fetch `Index Only Scan`s (`1,598` buffer hits in `TIMING ON`; `1,592` in `TIMING OFF`, `1.561 ms` execution, `0.552 ms` planning).

All timings below use server-side `EXPLAIN (ANALYZE, TIMING OFF, BUFFERS, FORMAT JSON)` (`10` warm-up + `50` measured runs on 3 independently initialized fresh `postgres:16` databases; `n = 3` for baseline):

| Measurement Stage | First Exec After Setup | Warmed Exec Median | Warmed Plan Median | Heap Fetches | Buffer Accesses (Warmed) | Speedup vs. 27,010.852 ms |
|---|---:|---:|---:|---:|---:|---:|
| Fresh DB Baseline (`slow_report.sql`, n=3) | â€” | 27,010.852 ms | 0.256 ms | â€” (Seq Scans) | 5,289,171 | 1Ã— |
| **Submitted `setup.sql` + `query.sql` (3 fresh DBs, pre-autovacuum)** | **8.258â€“10.319 ms** | **1.574â€“2.787 ms** | **0.167â€“0.259 ms** | **1,365** | **2,896** | **9,693Ã—â€“17,161Ã—** |
| **Existing DB After Autovacuum (final check)** | â€” | **0.9505 ms** | **0.154 ms** | **0** | **1,592** | â€” |
| Separate `VACUUM ANALYZE` experiment (3 fresh DBs, not in `setup.sql`) | 3.062â€“3.159 ms | 0.788â€“0.832 ms | 0.138â€“0.143 ms | 0 | 1,592 | 32,484Ã—â€“34,300Ã— |

Equivalence against `slow_report.sql` was verified via column/type checks, bidirectional `EXCEPT ALL`, and `ROW_NUMBER()` ordered comparison on the full `shoprush` dataset and isolated edge-case fixtures (zero orders, non-delivered statuses, delivered orders with zero items, exact boundary timestamps, fewer than 20 customers, ties around rank 20, and non-UTC timezone).

## Tradeoffs

- **Transaction safety vs. immediate visibility map:** Omitting `VACUUM` from `setup.sql` prevents transactional setup errors, leaving `1,365` heap fetches (`1.574â€“2.787 ms`) on freshly loaded databases until background autovacuum updates the visibility map (`0.9505 ms` on the existing database; `0.788â€“0.832 ms` in the separate `VACUUM ANALYZE` experiment).
- **Query-specific partial indexes:** Filtering `customers` and `orders` in the index predicates saves `31.12 MiB` of index storage and `379` buffer hits over general covering indexes, assuming the report's fixed city and date cutoffs.

## Reproduction

From `participants/`:

```bash
docker compose up -d
# Wait for init scripts to complete, then run setup.sql followed by query.sql:
psql -h localhost -p 5433 -U htc -d shoprush -f submissions/sevenhiremath/setup.sql
psql -h localhost -p 5433 -U htc -d shoprush -f submissions/sevenhiremath/query.sql
```
