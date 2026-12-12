# ShopRush Slow Query: Writeup

**Result: 60,142 ms → 2.8 ms (~21,000× faster). The output is byte-for-byte identical to the original query.**

| Metric | Original | Optimized |
|---|---|---|
| Execution time (EXPLAIN ANALYZE) | **60,142 ms** | **2.8 – 4.0 ms** (warm), ~3.1 ms (cold, after restart) |
| End-to-end latency (pgbench, incl. planning) | ~60 s | **2.40 ms** |
| Correctness | — | identical on **256-case parameter sweep** + edge-case suite |
| Planning time | 1.1 ms | 0.65 ms |
| Shared buffers touched | 5,289,171 | 1,977 |
| Full scans of `orders` | 398 (1M rows each) | 0 |
| Full scans of `order_items` | 154 (2.5M rows each) | 0 |
| Heap fetches | millions | **0** (all index-only scans) |
| JIT | 29 functions, ~210 ms compile | not triggered |

Environment: PostgreSQL 16, `shared_buffers=256MB`, `work_mem=16MB` (same as `docker-compose.yml`), data from `init/02_data.sql` (100k customers, 1M orders, 2.5M order items).

---

## 1. What was making the original query slow?

Full plan: [`plans/before_explain.txt`](plans/before_explain.txt)

1. **No supporting indexes.** The only indexes were the primary keys. Nothing indexed `orders.customer_id`, `order_items.order_id`, or `customers(city, created_at)`.
2. **Correlated subqueries ran once per customer, and each one was a full scan.** The outer filter matches **378** Mumbai customers. For each of them:
   - the `revenue` subquery seq-scanned **all 1,000,000 orders** to find that customer's rows, then hash-joined against a **seq scan of all 2,500,000 order_items** (~155 ms per customer × 378 ≈ **59 s**);
   - the `delivered_orders` subquery scanned all 1M orders again (for the 20 rows that survive the LIMIT).
   That adds up to ~5.3M buffer hits to produce 20 rows.
3. **Non-sargable date predicate.** `DATE(o.created_at) >= ...` wraps the column in a function, so a plain index on `created_at` could never be used as a range. Every row had to be fetched and passed through `date()` first.
4. **The same work done twice.** Both subqueries scan the same `orders` rows with the same filter.
5. **JIT overhead.** The huge cost estimate (≈33M) triggered JIT compilation with inlining and optimization, adding ~210 ms.

## 2. Approach

### a) Three covering indexes (`setup.sql`)

```sql
CREATE INDEX idx_customers_city_created
    ON customers (city, created_at) INCLUDE (id, name);

CREATE INDEX idx_orders_delivered_cust_created
    ON orders (customer_id, created_at) INCLUDE (id)
    WHERE status = 'delivered';

CREATE INDEX idx_order_items_order_cover
    ON order_items (order_id) INCLUDE (quantity, unit_price);

ANALYZE customers; ANALYZE orders; ANALYZE order_items;
COMMIT;   -- indexes are persisted even if the file is run with psql -1
VACUUM customers; VACUUM orders; VACUUM order_items;
```

| Index | Why |
|---|---|
| `customers (city, created_at) INCLUDE (id, name)` | Equality on `city` plus a range on `created_at` gives one contiguous range scan. `id` and `name` are included, so the driving set comes **entirely from the index** (6 buffers instead of a 100k-row seq scan). |
| `orders (customer_id, created_at) INCLUDE (id) WHERE status = 'delivered'` | A **partial index**: it stores only delivered orders (~70% of rows), so it is smaller and pre-filtered. The key `(customer_id, created_at)` turns "this customer's orders since date X" into a tight range seek. `INCLUDE (id)` provides the join key without touching the heap. |
| `order_items (order_id) INCLUDE (quantity, unit_price)` | Looks up an order's line items and holds the revenue inputs, so the revenue sum is an **index-only scan**. |
| `ANALYZE` → `COMMIT` → `VACUUM` | `ANALYZE` refreshes statistics. `VACUUM` sets the visibility map. Without it, a freshly loaded table can't do true index-only scans and falls back to heap fetches. In the final plan every scan shows `Heap Fetches: 0`. |

Total extra space: ~108 MB (6 MB + 27 MB + 75 MB). Setup takes ~1.5 s.

### b) Query rewrite (`query.sql`)

```sql
SELECT c.id, c.name, c.city,
       COALESCE(agg.delivered_orders, 0) AS delivered_orders,
       agg.revenue
FROM customers c
CROSS JOIN LATERAL (
    SELECT COUNT(*) AS delivered_orders, SUM(oi_sum.rev) AS revenue
    FROM orders o
    CROSS JOIN LATERAL (
        SELECT SUM(oi.quantity * oi.unit_price) AS rev
        FROM order_items oi
        WHERE oi.order_id = o.id
    ) oi_sum
    WHERE o.customer_id = c.id
      AND o.status = 'delivered'
      AND o.created_at >= TIMESTAMP '2025-10-03 00:00:00'
) agg
WHERE c.city = 'Mumbai'
  AND c.created_at >= TIMESTAMP '2026-01-01' - INTERVAL '30 days'
ORDER BY agg.revenue DESC NULLS LAST, c.id
LIMIT 20;
```

- **Sargable date filter.** `DATE(created_at) >= DATE '2026-01-01' - 90` (i.e. `>= 2025-10-03`) becomes `created_at >= TIMESTAMP '2025-10-03 00:00:00'`. For `timestamp without time zone` the two are exactly equivalent: a timestamp's date is on or after 2025-10-03 if and only if the timestamp is on or after midnight of 2025-10-03. The new form becomes part of the index range condition instead of a per-row filter.
- **One pass over orders instead of two.** Both metrics come from a single `LATERAL` aggregate, so each customer's orders are read once.
- **Per-order item sums.** The inner lateral sums each order's items with a single index-only seek. `COUNT(*)` then counts orders, not order×item rows, so `delivered_orders` stays correct.

### Why the results are identical

- `delivered_orders`: the same orders matched by the same predicate, counted once each. `COUNT(*)` over zero rows is `0`, as in the original scalar subquery. The `COALESCE` is a guard.
- `revenue`: summing per-order sums of `quantity * unit_price` gives the same NUMERIC value as one `SUM` over the join, because NUMERIC addition is exact. When there are no matching orders (or items), the result is `NULL`, as before, so `NULLS LAST` ordering and the `c.id` tie-breaker behave the same.
- Verified with `diff` against the original query's output on a fresh database: **identical, 20/20 rows**. Section 5 goes much further: 256 parameter combinations and a set of edge cases.

## 3. Final plan

Full plan: [`plans/after_explain.txt`](plans/after_explain.txt)

```
Limit (actual time=2.742..2.747 rows=20)  Buffers: shared hit=1977
  -> Sort  (top-N heapsort, 28kB)
     -> Nested Loop (rows=378)
        -> Index Only Scan using idx_customers_city_created on customers c   Heap Fetches: 0  (6 buffers)
        -> Aggregate (loops=378)
           -> Nested Loop
              -> Index Only Scan using idx_orders_delivered_cust_created on orders o   Heap Fetches: 0
                   Index Cond: customer_id = c.id AND created_at >= '2025-10-03'
              -> Aggregate (loops=276)
                 -> Index Only Scan using idx_order_items_order_cover on order_items oi   Heap Fetches: 0
                      Index Cond: order_id = o.id
Planning Time: 0.650 ms
Execution Time: 2.830 ms
```

Every table access is an index-only seek with zero heap fetches. The total work is ~2,000 buffer hits, compared with 5.3 million before.

## 4. Benchmarks without EXPLAIN overhead

`EXPLAIN ANALYZE` times every node, which inflates numbers at the millisecond scale. Real end-to-end latency was measured with `pgbench` (1 client, 6–8 s runs, warm cache). Simple protocol includes planning each run; prepared protocol is execution only.

| Query (all with the new indexes) | Planning | pgbench latency (simple) | pgbench latency (prepared) |
|---|---|---|---|
| **Submitted query** | **0.68 ms** | **2.40 ms** | **1.87 ms** |
| Original query text, unchanged | 0.88 ms | 2.67 ms | 2.01 ms |
| LEFT JOIN + GROUP BY with per-order lateral | 0.85 ms | 2.54 ms | 2.01 ms |
| Flat join + `COUNT(DISTINCT)` | 0.88 ms | 2.44 ms | 1.94 ms |
| Batched `= ANY(ARRAY(...))` CTE pipeline | 0.73 ms | 2.32 ms | 1.92 ms |

The submitted shape had the lowest planning time and the lowest execution time of the five. Where the time goes (pgbench, simple protocol):

| Stage | Cumulative latency |
|---|---|
| Round trip (`SELECT 1`) | 0.05 ms |
| + find the 378 customers (index-only) | 0.13 ms |
| + 378 seeks into the delivered-orders index | ~0.99 ms |
| + 276 seeks into the order-items index, sums, top-N sort | ~2.2–2.4 ms |

What remains is about 650 B-tree seeks, each touching ~3 already-cached pages. Without changing the schema, that is close to the floor.

## 5. Correctness: tested beyond the one sample output

Matching the 20 rows of one run is weak evidence, so the submission includes reproducible tests (`tests/`, see `tests/README.md`):

1. **Parameter sweep, 256 cases, 0 mismatches.** The original and optimized queries are rewritten with psql variables (`tests/original_param.sql`, `tests/query_param.sql`) and compared via md5 of their full output. The grid covers all 8 cities × customer windows of 1/7/30/120 days × order cutoffs of 2025-10-03, 2025-12-31, 2025-06-15 and 2024-01-01 × `LIMIT 20` and no limit. The narrow windows produce result sets with many `NULL`-revenue customers, which exercises `NULLS LAST` and the `c.id` tie-break.
2. **Edge cases, identical (`tests/edge_cases.sql`).** This runs inside a rolled-back transaction, so the database is untouched. It covers:
   - an order at exactly `2025-10-03 00:00:00` (must be included) and one at `2025-10-02 23:59:59.999999` (must be excluded), which proves the `DATE()` → timestamp rewrite is exact
   - a delivered order with **no items**: counted in `delivered_orders`, adds nothing to revenue
   - a customer whose only order has no items: `delivered_orders = 1`, `revenue = NULL`
   - a customer with no orders: `0`, `NULL`
   - two customers with an **exactly equal revenue**: ordered by `c.id`
   - an order with the wrong status, plus items that are updated, deleted and moved between orders before the comparison

## 6. Alternatives considered

- **The indexes do most of the work.** With these indexes in place, the unchanged original query also drops to ~2.7 ms, because the planner can seek on `customer_id` and filter `DATE()` afterwards. The rewrite adds a smaller but consistent gain: the date bound is part of the index condition rather than a post-filter, `orders` is read once instead of twice, and planning is 23% cheaper.
- **Tested, not submitted: a trigger-maintained `orders.order_revenue` column.** Covering it in the orders index removes every `order_items` lookup. That version **returned identical results on all 256 sweep cases and every edge case** (including the trigger handling item update, delete and move), and ran at **1.23 ms simple / 0.96 ms prepared**, about 2× faster. But it changes the schema, and in my measurement **inserting 50,000 order items went from 140 ms to 1,258 ms (~9× slower)**. For a reporting query, making every write pay that cost is the wrong trade, so the submission keeps the schema untouched.
- **Rejected: a materialized view.** It precomputes the answer and goes stale as soon as orders change. "Keep it correct" should hold for live data too.
- **Rejected: putting the date literal into the partial-index predicate** (`WHERE status='delivered' AND created_at >= '2025-10-03'`). The index would be smaller, but it is tied to one report window and useless the next day.
- **Index cost:** ~108 MB in total and ~1.5 s to build. `order_items(order_id)` is the foreign-key index any real deployment would want anyway. The `INCLUDE` columns are what make the scans index-only.
- **`setup.sql` is safe however it's run.** `VACUUM` can't run inside a transaction block, so under `psql -1` it would roll back the whole file, indexes included. The file therefore runs `COMMIT` before `VACUUM`, so the indexes are always saved first. I tested this on fresh databases with plain `psql -f`, `psql -1`, and `psql -1 -v ON_ERROR_STOP=1`: all three end with 3 indexes, identical results, `Heap Fetches: 0` and ~2.3 ms. The only output is a harmless `WARNING: there is no transaction in progress`. Even if `VACUUM` were skipped entirely, the query would still run in ~3.6 ms with identical results.

## Reproduce

```bash
psql -h localhost -p 5433 -U htc -d shoprush -f setup.sql
psql -h localhost -p 5433 -U htc -d shoprush -f query.sql
# compare with: psql ... -f challenge/slow_report.sql

# correctness suite (from this folder)
bash tests/sweep.sh                       # expect: 256 cases, 0 mismatches
psql -h localhost -p 5433 -U htc -d shoprush -At -q -f tests/edge_cases.sql \
  && diff edge_original.txt edge_optimized.txt && echo IDENTICAL

# latency
pgbench -h localhost -p 5433 -U htc -n -T 10 -f query.sql shoprush
```
