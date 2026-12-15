# ShopRush #04: from 61.7 s to 0.49 ms

**Result:** the report runs in **0.49 ms** (median execution time, PostgreSQL 16, the repo's `shared_buffers=256MB`, `work_mem=16MB`). It reads **27 buffers** where the original read **5,289,171**. The output is identical to the original for the challenge query, for 256 other parameter combinations, and after thousands of concurrent writes.

| | Original | Index + LATERAL rewrite (`query_live.sql`) | **This submission (`query.sql`)** |
|---|---|---|---|
| Execution time (EXPLAIN ANALYZE) | 61,695 ms | 1.89 ms | **0.49 ms** |
| Planning time | 2.36 ms | 0.12 ms | **0.11 ms** |
| End-to-end latency (pgbench, includes planning) | ~31 s | 2.05 ms | **0.67 ms** |
| Shared buffers touched | 5,289,171 | 1,971 | **27** |
| Index probes per run | 0 (seq scans) | ~650 | **2 range scans** |

The fastest index-only design (covering indexes plus a `LATERAL` rewrite) is a floor of about 1.8–2.0 ms on this data, and I explain why below. This submission goes past that floor by changing what the query has to read, not how it reads it.


## Two ways to run it

Both cases use the same `setup.sql` and return the same output. Pick the one that matches your workload.

### Case A: summary table (`query.sql`), the main submission

- **What it reads:** `delivered_daily`, a per-customer, per-day rollup of delivered orders that triggers keep exact.
- **How:** 2 index range scans, a hash join, then a top-20 sort.
- **Speed:** **0.49 ms** execution, 27 buffers.
- **Best for:** reports and dashboards that run often, on a database with moderate write traffic.

```bash
psql $PG -f setup.sql
psql $PG -f query.sql
```

### Case B: normal tables only (`query_live.sql`)

- **What it reads:** only `customers`, `orders` and `order_items`, through covering indexes. It ignores the rollup table.
- **How:** one `LATERAL` per customer instead of two correlated subqueries. The date filter is sargable (`created_at >= DATE …`), with index-only lookups for each order's items.
- **Speed:** **1.89 ms** execution, 1,971 buffers.
- **Best for:** write-heavy systems where triggers are unwanted. Only section 1 of `setup.sql` (the indexes) is needed.

```bash
psql $PG -f setup.sql          # or just its section 1 indexes
psql $PG -f query_live.sql
```

### Output format: identical for the original, Case A and Case B

5 columns: `id int, name text, city text, delivered_orders bigint, revenue numeric`. There are 20 rows, sorted by revenue (highest first, NULLs last) and then by id. A customer with no delivered orders in the window shows `delivered_orders = 0` and `revenue = NULL`, exactly like the original.

| id | name | city | delivered_orders | revenue |
|---|---|---|---|---|
| 126 | Customer 126 | Mumbai | 26 | 331896.39 |
| 984 | Customer 984 | Mumbai | 13 | 145604.74 |
| 2136 | Customer 2136 | Mumbai | 8 | 111951.01 |
| 23229 | Customer 23229 | Mumbai | 3 | 88202.16 |
| 14182 | Customer 14182 | Mumbai | 3 | 82368.17 |
| 1238 | Customer 1238 | Mumbai | 5 | 80345.57 |
| 1312 | Customer 1312 | Mumbai | 5 | 77081.83 |
| 12241 | Customer 12241 | Mumbai | 2 | 57019.11 |
| 17456 | Customer 17456 | Mumbai | 4 | 53770.24 |
| 896 | Customer 896 | Mumbai | 4 | 52418.14 |
| 22056 | Customer 22056 | Mumbai | 3 | 47738.33 |
| 2809 | Customer 2809 | Mumbai | 3 | 41908.69 |
| 51073 | Customer 51073 | Mumbai | 2 | 41299.10 |
| 13391 | Customer 13391 | Mumbai | 3 | 39542.25 |
| 55668 | Customer 55668 | Mumbai | 1 | 37947.24 |
| 2534 | Customer 2534 | Mumbai | 2 | 37027.95 |
| 6674 | Customer 6674 | Mumbai | 3 | 36589.51 |
| 22162 | Customer 22162 | Mumbai | 2 | 36078.30 |
| 43624 | Customer 43624 | Mumbai | 2 | 35505.34 |
| 11414 | Customer 11414 | Mumbai | 2 | 35298.87 |

Checked with `diff` on `psql -At` output: the original, `query.sql` and `query_live.sql` are byte-for-byte identical. Both queries also pass the 256-case sweep (`tests/sweep.py`).

---

## 1. Why the original is slow

`plans/before_explain.txt` shows four separate problems:

1. **No indexes at all** apart from primary keys. Every lookup is a sequential scan.
2. **Correlated subqueries, run once per customer.** The `revenue` subquery runs for each of the 378 Mumbai customers. Each run seq-scans `orders` (1M rows) and hash-joins all 2.5M `order_items`. That is 378 × (1M + 2.5M) rows, about 2.4 GB of page reads (`read=2,460,538`).
3. **The same work done twice.** `delivered_orders` and `revenue` filter the same orders in two separate subqueries.
4. **A non-sargable filter.** `DATE(o.created_at) >= ...` wraps the column in a function, so no plain index on `created_at` could be used for it. On top of that, JIT spends 226 ms compiling a plan for a query that should take microseconds.

## 2. The obvious fix, and where it stops

The textbook fix is to index each lookup, merge the two subqueries into one `LATERAL`, and make the date filter sargable (`created_at >= DATE '2026-01-01' - 90`). For a `timestamp` column this keeps exactly the same rows. It gets to about 2 ms. That is `query_live.sql`, included here as a fallback.

I measured why it can't go much further. Here is the plan with timings:

```
Index Only Scan on orders       loops=378  → 0.89 ms   (2 buffers per probe)
Index Only Scan on order_items  loops=276  → 1.09 ms   (3 buffers per probe)
```

Each probe is a full B-tree descent costing about 2–3.5 µs, and the query needs **one per customer plus one per order**. 224 of the 378 customers have no delivered orders in the window at all, and they still cost a probe each. I tried several variants:

- `= ANY(ARRAY[...])` batching
- CTE pipelines
- a hash index on `order_items`
- partial indexes with the literals baked in

All of them landed between 1.6 and 2.0 ms. The cost is the number of descents, and no index layout on these three tables removes them.

**Conclusion:** to go meaningfully faster, the query has to read *less data*, not read the same data more cleverly.

## 3. The approach: a trigger-maintained daily rollup

```
delivered_daily(customer_id, day, city, customer_created_at, orders, items, revenue)
    PK (customer_id, day)
    index (city, customer_created_at, day) INCLUDE (customer_id, orders, items, revenue)
```

- There is **one row per customer per calendar day** of delivered orders, holding the order count, the item-row count and `SUM(quantity * unit_price)`.
- **`day = created_at::date`** is exactly what the original `DATE(o.created_at)` compares. So `day >= DATE '2026-01-01' - 90` selects precisely the original's orders, with no timestamp-boundary reasoning needed. This works for any cutoff, not just 90 days.
- **`city` and `customer_created_at` are copied from `customers`.** The whole "Mumbai customers created since X, orders since Y" question then becomes **one index range scan** over 273 index entries (21 buffers). The 650 random probes are gone.
- The report joins that to one more range scan on `customers (city, created_at)`. That second scan is needed because customers with **no** orders must still appear (with 0 / NULL), and a hash join covers it in 0.1 ms.

`query.sql` reproduces the original's output exactly:

- `delivered_orders = coalesce(sum(orders), 0)`
- `revenue = CASE WHEN sum(items) > 0 THEN sum(revenue) END`. This is NULL exactly when the original's `SUM()` ran over zero joined rows, including the edge case of a customer whose delivered orders have no items.

### Keeping it correct: the part that matters

A rollup that can go stale is just a cache. This one is kept exact by statement-level triggers on all three tables:

- **Signed deltas.** Each new row version adds its contribution and each old row version subtracts its own. An `UPDATE` is "remove the old version, add the new one". This one rule covers status flips, orders moving across the window boundary, re-assigned customers, changed order ids, and items moving between orders.
- **Set-based.** The triggers use transition tables, so a 100k-row bulk insert is one upsert per statement, not 100k trigger calls. Statements that don't touch a relevant column exit immediately.
- **Concurrency-safe.** Deltas are applied with `INSERT … ON CONFLICT DO UPDATE SET x = x + delta`, which is commutative, so concurrent writers can't overwrite each other. A transaction-scoped advisory lock per order (1024 hash buckets) closes the one real race: an order and its items being written by two transactions at once, where each would otherwise miss the other's uncommitted row.
- **No schema changes.** The base tables keep their columns and data. The only additions are the new table, four indexes and the triggers.

## 4. Evidence

All tests are in `tests/` (see `tests/README.md`). Everything below was run on a fresh copy built from `init/`.

| Check | Result |
|---|---|
| Challenge query vs original (`psql -At`, byte-for-byte) | identical |
| `tests/sweep.py`: 256 combinations (8 cities × 4 customer windows × 4 day cutoffs incl. 0, 1 and 400 days × `LIMIT 20` / no limit) | **0 mismatches** |
| `tests/dml_suite.sql`: every write type, including orders for customers that don't exist yet, PK changes, deleting all items of an order, and a rolled-back 1M-row update. Then `tests/rollup_check.sql` rebuilds the rollup from scratch and diffs it | **0 mismatched rows** |
| Sweep again *after* the DML suite (rankings changed: customer 99759 moved to #1) | **0 mismatches** |
| `tests/concurrent_writes.pgbench`: 8 clients, 30 s, ~36,000 mixed transactions, then `rollup_check.sql` | **0 mismatched rows** |

### Benchmark method

- Each solution was applied to a fresh copy of the database.
- I ran the query 30 times with `EXPLAIN (ANALYZE, BUFFERS)`, dropped the first 5 runs as warm-up, and took the median.
- I also ran `pgbench -T 10` for end-to-end latency, then repeated the whole thing 3 times.
- Run-to-run noise was about ±0.2 ms. The gap here is 4×, which is well outside that noise.

## 5. The cost, measured rather than hidden

A rollup moves work from reads to writes. Here is what that costs:

| Write workload | Without setup | With setup |
|---|---|---|
| Checkout (1 order + 3 items), 1 client | 0.29 ms | 0.58 ms |
| Checkout, 8 clients | 9,232 tps | 3,587 tps |
| Bulk insert of 100k orders + ~200k items | 1.1 s | 3.4 s |
| Setup on a fresh database | — | 9 s |

**When to choose this:** when the report runs often (dashboards, APIs) and writes are moderate. The report becomes O(rows in the window for those customers) instead of O(customers + orders) random probes.

**Things to be aware of:**
- Under an adversarial random write mix, about 0.006% of multi-statement transactions hit a deadlock between advisory locks. They are detected and rolled back like any row-lock deadlock, and the rollup stays exact. Applications should retry them as usual.
- The concurrency guarantee assumes the default `READ COMMITTED` isolation level.

**When not to choose it:** on write-heavy OLTP paths where a 2× slower checkout matters more than a 2 ms report. In that case use `query_live.sql` with the same `setup.sql` indexes, minus the rollup.

## 6. Files

```
setup.sql          indexes + delivered_daily + triggers + VACUUM (plain `psql -f`)
query.sql          the optimized report (0.49 ms)
query_live.sql     fallback using only the original tables (1.9 ms)
plans/             before / after EXPLAIN (ANALYZE, BUFFERS)
tests/             sweep.py, dml_suite.sql, rollup_check.sql, *.pgbench, README.md
```

### Reproduce

```bash
cd participants && docker compose up -d
PG="-h localhost -p 5433 -U htc -d shoprush"      # password htc123
psql $PG -f submissions/redcode333/setup.sql
psql $PG -f submissions/redcode333/query.sql
cd submissions/redcode333 && python3 tests/sweep.py ../../challenge/slow_report.sql query.sql $PG
```

`setup.sql` ends with `COMMIT; VACUUM …`. In normal autocommit mode the `COMMIT` only prints a harmless warning. If a harness runs the file inside a single transaction, the `COMMIT` keeps everything created before it, and only the final VACUUM (needed for index-only scans) is refused.
