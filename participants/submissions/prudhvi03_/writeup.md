# ShopRush Slow Query Optimization Writeup

## 1. What Was Making the Original Query Slow?

Inspecting the schema (`init/01_schema.sql`), data distribution (`init/02_data.sql`), and `EXPLAIN (ANALYZE, BUFFERS)` output of `challenge/slow_report.sql` revealed four compounding bottlenecks:

1. **Zero secondary indexes**: Only primary key B-tree indexes (`id`) existed across `customers` (100,000 rows), `orders` (1,000,000 rows), `order_items` (2,500,000 rows), and `products` (5,000 rows). Every lookup by `city`, `customer_id`, `status`, `created_at`, or `order_id` forced a full sequential scan.
2. **Correlated `SubPlan 2` forced for every matching customer before `LIMIT 20`**: Because the query sorts by `revenue DESC NULLS LAST, c.id`, PostgreSQL had to compute `revenue` for all **378** matching Mumbai customers (`created_at >= '2025-12-02'`) before applying `LIMIT 20`:
   - `Seq Scan on orders` (1,000,000 rows) executed **378 times** (`2,693,250` buffer hits).
   - For the **154** customers who had at least one matching order, `Seq Scan on order_items` (2,500,000 rows) executed **154 times** (`2,452,296` buffer accesses).
3. **Correlated `SubPlan 1` re-scanned `orders` 20 more times**: After the Top-N heapsort selected the top 20 customers, `SubPlan 1` (`COUNT(*)`) ran **20** additional full sequential scans of `orders` (`142,500` buffer hits).
4. **Non-sargable date expression (`DATE(o.created_at) >= DATE '2026-01-01' - 90`)**: Wrapping `o.created_at` (`TIMESTAMP WITHOUT TIME ZONE`) in `DATE(...)` prevented standard B-tree range predicates directly on `o.created_at`.

In total, the original query touched **5,289,171 shared buffers** (~40+ GB of buffer I/O) and took **36.18 seconds** wall-clock (**55.96 seconds** under `EXPLAIN (ANALYZE, BUFFERS)`).

---

## 2. Optimization Approach

### A. Covering & Partial Indexes (`setup.sql`)
We added three general-purpose indexes tailored to the access path, using `INCLUDE` columns so PostgreSQL can satisfy all filters, joins, and aggregations via **Index-Only Scans** without touching table heaps:

1. **`idx_customers_city_created_at`** on `customers (city, created_at) INCLUDE (id, name)`:
   Quickly isolates the 378 matching Mumbai customers in a single contiguous index range scan (`6` buffers).
2. **`idx_orders_delivered_customer_created_at`** on `orders (customer_id, created_at) INCLUDE (id) WHERE status = 'delivered'`:
   Partial covering index over delivered orders (~70% of the table), enabling fast per-customer range lookups (`276` matching orders across the 378 customers).
3. **`idx_order_items_order_id_cov`** on `order_items (order_id) INCLUDE (quantity, unit_price)`:
   Covers the foreign key join and line-item revenue calculation (`quantity * unit_price`) without scanning the 124 MB `order_items` heap.

`ANALYZE` is run afterward so the planner immediately uses accurate statistics.

### B. Query Rewrite (`query.sql`)
1. **Single-pass nested `CROSS JOIN LATERAL` aggregation**:
   - Replaced the two separate correlated `SELECT`-list subqueries (`SubPlan 1` and `SubPlan 2`) with a single `CROSS JOIN LATERAL` per customer over `orders` and an inner `CROSS JOIN LATERAL` per order over `order_items`.
   - Using ungrouped aggregates inside `LATERAL` guarantees exact semantic parity with the original query:
     - Customers with 0 delivered orders still appear with `delivered_orders = 0` and `revenue = NULL`.
     - Delivered orders with 0 `order_items` still count toward `delivered_orders` without contributing to `revenue`.
     - Avoids `COUNT(DISTINCT o.id)` sorting overhead and avoids probing `order_items` for customers who have no delivered orders (only 276 probes instead of 500).
2. **Sargable timestamp predicate**:
   - Rewrote `DATE(o.created_at) >= DATE '2026-01-01' - 90` to the mathematically identical `o.created_at >= (DATE '2026-01-01' - 90)::timestamp` (`>= '2025-10-03 00:00:00'`), allowing direct index range scans on `orders.created_at`.

---

## 3. Performance Comparison

All benchmarks were executed on the provided Docker `postgres:16` environment (`shared_buffers=256MB`, `work_mem=16MB`) on a fresh copy of the `shoprush` database.

| Metric | Original (`challenge/slow_report.sql`) | Optimized (`setup.sql` + `query.sql`) | Improvement |
|---|---:|---:|---:|
| **Wall-clock time (`\timing on`)** | 36,177.648 ms (36.18 s) | 9.732 ms (cold) / 4.189 ms (warm) | **~3,717x (cold) / ~8,636x (warm)** |
| **`EXPLAIN (ANALYZE, BUFFERS)` Execution Time** | 55,959.029 ms | 2.925 ms | **~19,131x faster** |
| **Planning Time** | 0.502 ms | 0.683 ms | ~0.7 ms |
| **Shared Buffers Accessed** | 5,289,171 (`hit=2,855,583`, `read=2,433,588`) | 1,977 (`hit=1,977`, `Heap Fetches: 0`) | **~2,675x less I/O** |
| **Result Equivalence (`EXCEPT ALL`)** | Baseline (20 rows / 378 total) | **0 row differences** | **100% identical** |

*(Note: `setup.sql` builds all three indexes and runs `ANALYZE` in ~1.61 seconds total.)*

---

## 4. Execution Plans (Before vs. After)

### Before (`challenge/slow_report.sql`)
```text
 Limit  (cost=30071139.69..32105874.13 rows=20 width=65) (actual time=55446.916..55941.787 rows=20 loops=1)
   Buffers: shared hit=2855583 read=2433588
   ->  Result  (cost=30071139.69..71071038.75 rows=403 width=65) (actual time=55263.275..55758.119 rows=20 loops=1)
         Buffers: shared hit=2855583 read=2433588
         ->  Sort  (cost=30071139.69..30071140.69 rows=403 width=57) (actual time=55237.674..55237.705 rows=20 loops=1)
               Sort Key: ((SubPlan 2)) DESC NULLS LAST, c.id
               Sort Method: top-N heapsort  Memory: 27kB
               Buffers: shared hit=2713083 read=2433588
               ->  Seq Scan on customers c  (cost=0.00..30071128.96 rows=403 width=57) (actual time=341.749..55236.469 rows=378 loops=1)
                     Filter: ((created_at >= '2025-12-02 00:00:00'::timestamp without time zone) AND (city = 'Mumbai'::text))
                     Rows Removed by Filter: 99622
                     Buffers: shared hit=2713077 read=2433588
                     SubPlan 2
                       ->  Aggregate  (cost=74611.68..74611.69 rows=1 width=32) (actual time=146.104..146.104 rows=1 loops=378)
                             Buffers: shared hit=2711958 read=2433588
                             ->  Hash Join  (cost=27125.06..74611.58 rows=12 width=10) (actual time=47.328..146.079 rows=2 loops=378)
                                   Hash Cond: (oi.order_id = o_1.id)
                                   Buffers: shared hit=2711958 read=2433588
                                   ->  Seq Scan on order_items oi  (cost=0.00..40924.00 rows=2500000 width=14) (actual time=0.018..146.903 rows=2500000 loops=154)
                                         Buffers: shared hit=18708 read=2433588
                                   ->  Hash  (cost=27125.00..27125.00 rows=5 width=4) (actual time=27.207..27.207 rows=1 loops=378)
                                         Buckets: 1024  Batches: 1  Memory Usage: 9kB
                                         Buffers: shared hit=2693250
                                         ->  Seq Scan on orders o_1  (cost=0.00..27125.00 rows=5 width=4) (actual time=20.848..27.201 rows=1 loops=378)
                                               Filter: ((customer_id = c.id) AND (status = 'delivered'::text) AND (date(created_at) >= '2025-10-03'::date))
                                               Rows Removed by Filter: 999999
                                               Buffers: shared hit=2693250
         SubPlan 1
           ->  Aggregate  (cost=27125.01..27125.02 rows=1 width=8) (actual time=26.006..26.006 rows=1 loops=20)
                 Buffers: shared hit=142500
                 ->  Seq Scan on orders o  (cost=0.00..27125.00 rows=5 width=0) (actual time=3.602..25.990 rows=5 loops=20)
                       Filter: ((customer_id = c.id) AND (status = 'delivered'::text) AND (date(created_at) >= '2025-10-03'::date))
                       Rows Removed by Filter: 999995
                       Buffers: shared hit=142500
 Planning:
   Buffers: shared hit=177
 Planning Time: 0.502 ms
 Execution Time: 55959.029 ms
```

### After (`setup.sql` + `query.sql`)
```text
 Limit  (cost=5496.86..5496.91 rows=20 width=65) (actual time=2.857..2.861 rows=20 loops=1)
   Buffers: shared hit=1977
   ->  Sort  (cost=5496.86..5497.87 rows=403 width=65) (actual time=2.855..2.858 rows=20 loops=1)
         Sort Key: (sum((sum(((oi.quantity)::numeric * oi.unit_price))))) DESC NULLS LAST, c.id
         Sort Method: top-N heapsort  Memory: 28kB
         Buffers: shared hit=1977
         ->  Nested Loop  (cost=13.95..5486.13 rows=403 width=65) (actual time=0.120..2.699 rows=378 loops=1)
               Buffers: shared hit=1971
               ->  Index Only Scan using idx_customers_city_created_at on customers c  (cost=0.42..24.48 rows=403 width=25) (actual time=0.047..0.102 rows=378 loops=1)
                     Index Cond: ((city = 'Mumbai'::text) AND (created_at >= '2025-12-02 00:00:00'::timestamp without time zone))
                     Heap Fetches: 0
                     Buffers: shared hit=6
               ->  Aggregate  (cost=13.53..13.54 rows=1 width=40) (actual time=0.006..0.006 rows=1 loops=378)
                     Buffers: shared hit=1965
                     ->  Nested Loop  (cost=4.93..13.52 rows=2 width=32) (actual time=0.004..0.006 rows=1 loops=378)
                           Buffers: shared hit=1965
                           ->  Index Only Scan using idx_orders_delivered_customer_created_at on orders o  (cost=0.42..4.46 rows=2 width=4) (actual time=0.002..0.002 rows=1 loops=378)
                                 Index Cond: ((customer_id = c.id) AND (created_at >= '2025-10-03 00:00:00'::timestamp without time zone))
                                 Heap Fetches: 0
                                 Buffers: shared hit=1135
                           ->  Aggregate  (cost=4.51..4.52 rows=1 width=32) (actual time=0.004..0.004 rows=1 loops=276)
                                 Buffers: shared hit=830
                                 ->  Index Only Scan using idx_order_items_order_id_cov on order_items oi  (cost=0.43..4.48 rows=3 width=10) (actual time=0.003..0.003 rows=3 loops=276)
                                       Index Cond: (order_id = o.id)
                                       Heap Fetches: 0
                                       Buffers: shared hit=830
 Planning:
   Buffers: shared hit=246
 Planning Time: 0.683 ms
 Execution Time: 2.925 ms
```
