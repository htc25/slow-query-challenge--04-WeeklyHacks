# ShopRush slow report: 57 s → 3.2 ms, same results

| | Original | Optimized |
|---|---|---|
| Wall-clock time per run | 56,474 ms / 57,202 ms (two fresh databases) | 3.2–3.5 ms (pgbench average; ten measurements of 1,800–3,100 runs each) |
| Buffer accesses | 5,289,165 (2,431,506 of them reads) | 2,032 (all cache hits) |

About 17,000× faster. `verify.sql` shows the output is identical: same 20 rows, same values, same order.

What changed:

- **`setup.sql`** adds three indexes. They do almost all of the work.
- **`query.sql`** changes one condition, in both subqueries: `DATE(o.created_at) >= DATE '2026-01-01' - 90` becomes `o.created_at >= DATE '2026-01-01' - 90`. Nothing else in the query changed.

I measured rewrites of the query as well (section 4). None of them beat this minimal change once the indexes exist.

## 1. What made the original slow

Plan of the original query (`EXPLAIN (ANALYZE, BUFFERS)`, full text in section 6):

- **The revenue subquery runs 378 times.** `ORDER BY revenue` means PostgreSQL has to compute revenue for every matching customer (378 of them: Mumbai, created on or after 2025-12-02) before it can sort and keep 20. So `SubPlan 2` shows `loops=378`.
- **Each of those runs reads the whole `orders` table.** `orders.customer_id` has no index, so every run is a sequential scan of 1,000,000 rows (`Rows Removed by Filter: 999999`), about 46 ms each.
- **154 of those runs also read the whole `order_items` table.** `order_items.order_id` has no index either. For the 154 customers that do have matching orders, the subquery hash-joins against a full scan of 2,500,000 rows, about 224 ms each. For the other 224 the hash table is empty, so PostgreSQL skips that scan (`loops=154` against `loops=378`).
- **`order_items` never stays in memory.** At 124 MB it is bigger than a quarter of `shared_buffers` (256 MB), so PostgreSQL reads it through a small ring buffer instead of caching it. Every one of the 154 scans reads it again: `read=2431506` pages, about 18.5 GiB of page reads for one report.
- **`DATE(o.created_at)` cannot be searched in an index.** Wrapping the column in a function means even an index on `created_at` could not be used as a range. Every row is computed and compared.
- **`customers` is a sequential scan** of 100,000 rows to find the 378.
- **The count subquery is not the problem.** `SubPlan 1` runs only 20 times. PostgreSQL already defers it until after the sort and limit (the `Result` node above the `Sort`). Reading each customer's orders twice only happens for 20 customers.
- **JIT compilation added 184 ms**, because the estimated cost (33 million) is far above the JIT threshold.

In short, a correlated subquery that the sort depends on runs 378 times, and none of its lookups has an index. Every run scans all of `orders`, and 154 of them also scan all of `order_items`.

## 2. What I changed

### setup.sql: three indexes

| Index | Used for | Size |
|---|---|---|
| `customers (city, created_at) INCLUDE (id, name)` | the `WHERE` on customers | 6 MB |
| `orders (customer_id, created_at) INCLUDE (id) WHERE status = 'delivered'` | the per-customer lookup in both subqueries | 27 MB |
| `order_items (order_id) INCLUDE (quantity, unit_price)` | the per-order join for revenue | 75 MB |

- **Column order.** The equality column comes first and the range column second. A lookup on `customer_id = c.id AND created_at >= '2025-10-03'` then lands directly on that customer's orders inside the window and reads nothing else.
- **Partial on `status = 'delivered'`.** Both subqueries filter on it, so the index only holds delivered orders: 27 MB, against 47 MB for `(customer_id, status, created_at)`. It is also faster (3.24 ms vs 3.47 ms, section 4).
- **`INCLUDE` columns.** Each index holds every column the query reads from its table. All three lookups become index-only scans with `Heap Fetches: 0`, and the tables themselves are never read.
- **`IF NOT EXISTS`** makes the file safe to run twice. It builds in 2–2.5 s on this data.

### query.sql: one condition

`DATE(o.created_at) >= DATE '2026-01-01' - 90` becomes `o.created_at >= DATE '2026-01-01' - 90`.

**Why the rows are the same.** `created_at` is `timestamp without time zone`. When a date is compared with a timestamp, the date counts as midnight of that day, so the new condition is `created_at >= 2025-10-03 00:00:00`:

- A timestamp at or after that midnight has a date of 2025-10-03 or later.
- A timestamp before it has a date of 2025-10-02 or earlier.

So the two conditions keep exactly the same orders. There are no time zones involved: both sides are without time zone.

**Why it is faster.** Without the function, the date becomes part of the index search: `Index Cond: ((customer_id = c.id) AND (created_at >= '2025-10-03'::date))`. With `DATE()` left in, only `customer_id` can be used, and every delivered order the customer ever placed is read and filtered. With the same indexes, this change takes the query from 3.62 ms to 3.24 ms.

## 3. How I checked the results are identical

- **`verify.sql`** (included) runs the original and the optimized query side by side. It counts rows that appear in one result but not the other, using `EXCEPT ALL` in both directions so duplicates and NULLs count too. Result: `20 | 20 | 0`. Both queries keep the same `ORDER BY`, and it is a total order (`c.id` is unique), so the same rows also means the same order.
- **Byte comparison.** The psql output of both queries matches byte for byte: the top 20, and all 378 rows with the `LIMIT` removed.
- **Edge cases.** I inserted these rows inside a transaction, compared all rows, then rolled back. Result: `380 | 380 | 0`, and the values moved as expected (customer 984: 13 → 14 orders and +3000.00 revenue, from the order at the cutoff only).
  - a delivered order with no items
  - one order exactly at 2025-10-03 00:00:00 and one at 2025-10-02 23:59:59.999999
  - a cancelled order inside the window
  - a new Mumbai customer whose only order has no items
  - a new Mumbai customer with no orders
- **The check itself.** Changing the optimized cutoff from 90 to 91 days makes `verify.sql` report 4 mismatched rows, so it does catch differences.
- **Fresh database.** After `docker compose down -v` and `up -d`, I ran `setup.sql`, the byte comparison and `verify.sql`. All matched (`20 | 20 | 0`).

## 4. Measurements

Setup: the repo's `docker-compose.yml` (postgres:16, `shared_buffers=256MB`, `work_mem=16MB`, everything else default), Docker Desktop on Windows, one client.

### Before / after

| Metric | Original | Optimized |
|---|---|---|
| Wall clock, psql `\timing` | 56,473.785 ms; 57,201.653 ms on a second fresh database | 4.3 ms (median of 31 in one session) |
| Wall clock, first run in a new psql session | — | 6.7–12.2 ms (median 7.8 ms of 15); a new connection first loads catalog data for the tables and indexes |
| Wall clock, pgbench average, simple protocol | — | 3.2–3.5 ms (ten measurements of 1,800–3,100 runs) |
| `EXPLAIN (ANALYZE, BUFFERS)` Execution Time | 87,545.557 ms | 2.668 ms (the plan in section 6); medians of 31 runs: 3.4–3.7 ms |
| Planning Time | 0.335 ms | 0.290 ms (the plan in section 6); medians of 31 runs: 0.39–0.45 ms |
| Buffers | 2,857,659 hit + 2,431,506 read | 2,032 hit, 0 read |
| JIT | 184 ms | not used (estimated cost 9,536) |

`EXPLAIN ANALYZE` makes the original look slower than it is: 87.5 s against 56.5 s without it, because timing every row of the 2.5-million-row joins costs extra. The ~17,000× figure uses the plain wall-clock times on both sides. Planning takes slightly longer than for the original because there are more indexes to consider.

### What each change contributes

All figures are pgbench average latency, in ms.

| Indexes | Original query | Submitted query |
|---|---|---|
| none | 56,474–57,202 (psql `\timing`) | — |
| plain `orders (customer_id)` and `order_items (order_id)` only | 18.63 | 18.83 |
| final set, but the orders index not partial: `(customer_id, status, created_at) INCLUDE (id)`, 47 MB | 3.89 | 3.47 |
| final set without the customers index | — | 12.07 |
| **final set (`setup.sql`)** | 3.62 | **3.24** |

- Plain indexes on the two foreign keys already remove the full scans of `orders` and `order_items` (57 s → 19 ms). About half of what is left is the sequential scan of `customers`. The rest is reading table rows for every order and item found.
- Making the indexes covering (index-only) and putting the date inside the index takes it to 3–4 ms.
- The customers index is worth about 9 ms on its own: it replaces the scan of 100,000 customers.

### Rewrites I measured and did not use

All with the final indexes, measured interleaved:

| Query shape | pgbench, simple protocol | pgbench, prepared |
|---|---|---|
| **Submitted** (original structure, `DATE()` removed) | **3.20–3.28 ms** | **2.67–2.70 ms** |
| One pass with `CROSS JOIN LATERAL` (count and revenue per customer, revenue per order) | 3.25–3.28 ms | 2.84–2.87 ms |
| `LEFT JOIN` + `GROUP BY c.id` with `COUNT(DISTINCT o.id)` | 3.78–3.88 ms | 3.11 ms |

**Why merging the two subqueries doesn't help.** The count only runs for the 20 rows that survive the `LIMIT`. Merging it into the revenue lookup saves 20 small index lookups but adds work to all 378 revenue lookups: an extra aggregate per order in the `LATERAL` form, or a sort for `COUNT(DISTINCT)`. In `EXPLAIN ANALYZE` (median of 31) the `LATERAL` form executes in 3.73–3.96 ms against 3.45–3.63 ms for the submitted query.

**Without indexes, the `GROUP BY` form is the one to use.** It reads each table once with hash joins and takes about 0.23 s. The other two shapes look up each customer separately, which only pays off with the indexes; with them, per-customer lookups are another ~70× faster.

## 5. Notes

- **Timing right after loading.** An index-only scan only skips the table for pages that the visibility map marks as all-visible. A freshly loaded database has no such marks until autovacuum processes the tables, which here happened about 45 s after the database started. Until then the same plan visits the table for each row it returns: 5.1 ms instead of 3.2 ms (measured right after `setup.sql` on a fresh database).
  - Running `VACUUM (ANALYZE);` after `setup.sql` gets the steady-state numbers immediately.
  - I left `VACUUM` out of `setup.sql` on purpose. It cannot run inside a transaction block, so a runner that executes the file as one transaction would fail and roll back the indexes with it.
- **Not done, on purpose:**
  - No precomputed results: no materialized view, summary table, trigger or stored revenue.
  - No server setting changes.
  - No indexes tied to this run's literal values. I measured one: an orders index limited to `created_at >= DATE '2026-01-01' - 90` (86,000 entries instead of 700,000) makes this exact query about 0.4 ms faster (2.9 ms against 3.3 ms, three interleaved rounds). I did not use it. It serves no report whose window starts before 2025-10-03, and as new orders arrive it grows into a second copy of the general index that every insert has to maintain. A customers index limited to `city = 'Mumbai'` made no difference: the planner kept the general one. The status filter is different. It is a fixed category that the report always uses.
- **Cost.** The three indexes take 111 MB in total. Every insert into `orders` and `order_items` maintains one more index on each table.

## 6. Execution plans

### Before

`EXPLAIN (ANALYZE, BUFFERS, SETTINGS)` of `challenge/slow_report.sql`:

```
 Limit  (cost=30966480.25..33001214.70 rows=20 width=66) (actual time=86701.065..87543.560 rows=20 loops=1)
   Buffers: shared hit=2857659 read=2431506
   ->  Result  (cost=30966480.25..73187219.99 rows=415 width=66) (actual time=86518.710..87361.177 rows=20 loops=1)
         Buffers: shared hit=2857659 read=2431506
         ->  Sort  (cost=30966480.25..30966481.29 rows=415 width=58) (actual time=86474.427..86474.469 rows=20 loops=1)
               Sort Key: ((SubPlan 2)) DESC NULLS LAST, c.id
               Sort Method: top-N heapsort  Memory: 27kB
               Buffers: shared hit=2715159 read=2431506
               ->  Seq Scan on customers c  (cost=0.00..30966469.21 rows=415 width=58) (actual time=490.090..86472.977 rows=378 loops=1)
                     Filter: ((created_at >= '2025-12-02 00:00:00'::timestamp without time zone) AND (city = 'Mumbai'::text))
                     Rows Removed by Filter: 99622
                     Buffers: shared hit=2715159 read=2431506
                     SubPlan 2
                       ->  Aggregate  (cost=74611.68..74611.69 rows=1 width=32) (actual time=228.737..228.737 rows=1 loops=378)
                             Buffers: shared hit=2714040 read=2431506
                             ->  Hash Join  (cost=27125.06..74611.58 rows=12 width=10) (actual time=77.167..228.709 rows=2 loops=378)
                                   Hash Cond: (oi.order_id = o_1.id)
                                   Buffers: shared hit=2714040 read=2431506
                                   ->  Seq Scan on order_items oi  (cost=0.00..40924.00 rows=2500000 width=14) (actual time=0.025..223.910 rows=2500000 loops=154)
                                         Buffers: shared hit=20790 read=2431506
                                   ->  Hash  (cost=27125.00..27125.00 rows=5 width=4) (actual time=46.182..46.182 rows=1 loops=378)
                                         Buckets: 1024  Batches: 1  Memory Usage: 9kB
                                         Buffers: shared hit=2693250
                                         ->  Seq Scan on orders o_1  (cost=0.00..27125.00 rows=5 width=4) (actual time=35.391..46.174 rows=1 loops=378)
                                               Filter: ((customer_id = c.id) AND (status = 'delivered'::text) AND (date(created_at) >= '2025-10-03'::date))
                                               Rows Removed by Filter: 999999
                                               Buffers: shared hit=2693250
         SubPlan 1
           ->  Aggregate  (cost=27125.01..27125.02 rows=1 width=8) (actual time=44.322..44.323 rows=1 loops=20)
                 Buffers: shared hit=142500
                 ->  Seq Scan on orders o  (cost=0.00..27125.00 rows=5 width=0) (actual time=6.095..44.303 rows=5 loops=20)
                       Filter: ((customer_id = c.id) AND (status = 'delivered'::text) AND (date(created_at) >= '2025-10-03'::date))
                       Rows Removed by Filter: 999995
                       Buffers: shared hit=142500
 Settings: work_mem = '16MB'
 Planning:
   Buffers: shared hit=8
 Planning Time: 0.335 ms
 JIT:
   Functions: 29
   Options: Inlining true, Optimization true, Expressions true, Deforming true
   Timing: Generation 1.804 ms, Inlining 21.981 ms, Optimization 90.952 ms, Emission 69.614 ms, Total 184.350 ms
 Execution Time: 87545.557 ms
```

### After

`EXPLAIN (ANALYZE, BUFFERS, SETTINGS)` of `query.sql` after `setup.sql`, third run in the session:

```
 Limit  (cost=8935.69..9536.34 rows=20 width=66) (actual time=2.541..2.607 rows=20 loops=1)
   Buffers: shared hit=2032
   ->  Result  (cost=8935.69..21339.11 rows=413 width=66) (actual time=2.540..2.603 rows=20 loops=1)
         Buffers: shared hit=2032
         ->  Sort  (cost=8935.69..8936.72 rows=413 width=58) (actual time=2.518..2.520 rows=20 loops=1)
               Sort Key: ((SubPlan 2)) DESC NULLS LAST, c.id
               Sort Method: top-N heapsort  Memory: 27kB
               Buffers: shared hit=1971
               ->  Index Only Scan using customers_city_created_at_idx on customers c  (cost=0.42..8924.70 rows=413 width=58) (actual time=0.086..2.399 rows=378 loops=1)
                     Index Cond: ((city = 'Mumbai'::text) AND (created_at >= '2025-12-02 00:00:00'::timestamp without time zone))
                     Heap Fetches: 0
                     Buffers: shared hit=1971
                     SubPlan 2
                       ->  Aggregate  (cost=21.53..21.54 rows=1 width=32) (actual time=0.006..0.006 rows=1 loops=378)
                             Buffers: shared hit=1965
                             ->  Nested Loop  (cost=0.85..21.49 rows=5 width=10) (actual time=0.003..0.005 rows=2 loops=378)
                                   Buffers: shared hit=1965
                                   ->  Index Only Scan using orders_delivered_customer_created_at_idx on orders o_1  (cost=0.42..8.46 rows=2 width=4) (actual time=0.002..0.002 rows=1 loops=378)
                                         Index Cond: ((customer_id = c.id) AND (created_at >= '2025-10-03'::date))
                                         Heap Fetches: 0
                                         Buffers: shared hit=1135
                                   ->  Index Only Scan using order_items_order_id_idx on order_items oi  (cost=0.43..6.48 rows=3 width=14) (actual time=0.002..0.003 rows=3 loops=276)
                                         Index Cond: (order_id = o_1.id)
                                         Heap Fetches: 0
                                         Buffers: shared hit=830
         SubPlan 1
           ->  Aggregate  (cost=8.47..8.48 rows=1 width=8) (actual time=0.004..0.004 rows=1 loops=20)
                 Buffers: shared hit=61
                 ->  Index Only Scan using orders_delivered_customer_created_at_idx on orders o  (cost=0.42..8.46 rows=2 width=0) (actual time=0.002..0.003 rows=5 loops=20)
                       Index Cond: ((customer_id = c.id) AND (created_at >= '2025-10-03'::date))
                       Heap Fetches: 0
                       Buffers: shared hit=61
 Settings: work_mem = '16MB'
 Planning:
   Buffers: shared hit=17
 Planning Time: 0.290 ms
 Execution Time: 2.668 ms
```

## 7. Reproduce

Run from this folder; Docker Compose finds `participants/docker-compose.yml` in a parent directory. Start from a fresh database and wait until the initial data load has finished.

```bash
docker compose up -d
docker compose exec -T db psql -U htc -d shoprush < setup.sql
docker compose exec -T db psql -U htc -d shoprush < verify.sql   # 20 | 20 | 0
(echo '\timing on'; cat query.sql) | docker compose exec -T db psql -U htc -d shoprush
```
