# ShopRush — Slow Query Optimization Writeup

## 1. What Was Making the Original Query Slow?

1. **Correlated Subqueries in `SELECT`:**
   For every matching customer in Mumbai (`378` rows), `slow_report.sql` executed two separate correlated subqueries:
   - `SubPlan 2` scanned `orders` (1,000,000 rows) 378 times and `order_items` (2,500,000 rows) 154 times.
   - `SubPlan 1` scanned `orders` another 20 times for the top-20 output rows.
2. **Non-Sargable Date Predicate:**
   `DATE(o.created_at) >= DATE '2026-01-01' - 90` wrapped `o.created_at` in `DATE(...)`, preventing PostgreSQL from using a standard B-tree index on `o.created_at`.
3. **Missing Secondary Indexes:**
   `01_schema.sql` only defined primary keys on `id`. Filtering `customers` by `(city, created_at)`, `orders` by `(customer_id, status, created_at)`, and joining `order_items` by `order_id` all forced full sequential scans.

---

## 2. Optimization Approach

### A. Covering & Partial Indexes (`setup.sql`)
- `idx_customers_city_created` on `customers (city, created_at) INCLUDE (id, name)` — enables an **Index-Only Scan** for the Mumbai + 30-day filter.
- `idx_orders_cust_created_delivered` on `orders (customer_id, created_at) INCLUDE (id) WHERE status = 'delivered'` — a **partial covering index** indexing only delivered orders, enabling an **Index-Only Scan** per customer.
- `idx_order_items_order_id_inc` on `order_items (order_id) INCLUDE (quantity, unit_price)` — enables an **Index-Only Scan** when aggregating item revenue.

### B. Query Rewrite (`query.sql`)
- Replaced both correlated subqueries with a `target_customers` CTE joined once to `orders` and `order_items` (`LEFT JOIN`) and aggregated via `GROUP BY o.customer_id` using `COUNT(DISTINCT o.id)` and `SUM(oi.quantity * oi.unit_price)`.
- Rewrote `DATE(o.created_at) >= DATE '2026-01-01' - 90` to the sargable equivalent `o.created_at >= TIMESTAMP '2026-01-01' - INTERVAL '90 days'`.
- Preserved exact `NULL` / `0` semantics (`COALESCE(ot.delivered_orders, 0)` and `LEFT JOIN` for `revenue`).

---

## 3. Results & Benchmarks

| Metric | Before (`slow_report.sql`) | After (`setup.sql` + `query.sql`) | Improvement |
|---|---|---|---|
| **Execution Time** | `46,028.825 ms` (~46.0 s) | `2.102 ms` | **~21,897x faster** |
| **Buffer Accesses** | `5,146,665` (`hit=2,699,451 read=2,447,214`) | `1,978` (`hit=1,978 read=0`) | **99.96% fewer buffers** |
| **Scan Types** | Repeated `Seq Scan` on all tables | `Index Only Scan` on all 3 tables | **0 heap fetches on orders/items** |
| **Output Equivalence** | 20 rows | 20 rows (byte-for-byte identical) | **100% preserved** |

### Before Execution Plan (Summary)
```text
Execution Time: 46028.825 ms
Buffers: shared hit=2699451 read=2447214
- Seq Scan on customers (Rows Removed by Filter: 99622)
- SubPlan 2 (loops=378): Seq Scan on orders (loops=378) + Seq Scan on order_items (loops=154)
- SubPlan 1 (loops=20): Seq Scan on orders (loops=20)
```

### After Execution Plan (Summary)
```text
Execution Time: 2.102 ms
Buffers: shared hit=1978
- CTE target_customers: Index Only Scan using idx_customers_city_created (rows=378)
- Nested Loop: Index Only Scan using idx_orders_cust_created_delivered (Heap Fetches: 0)
- Nested Loop Left Join: Index Only Scan using idx_order_items_order_id_inc (Heap Fetches: 0)
- GroupAggregate -> Hash Left Join -> Sort (top-N heapsort) -> Limit (20 rows)
```
