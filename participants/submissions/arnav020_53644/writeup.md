# ShopRush slow query — arnav020_53644

**27.5 s → 2.3 ms execution (about 1.6 ms end to end once warm), with output byte-identical to the original.**
That output matches on the challenge data, on 18 adversarial datasets built to break equivalence, and in a 6,468-case sweep over other cities, date windows and limits.

| | Original | Optimized |
|---|---:|---:|
| Execution time, `EXPLAIN (ANALYZE, BUFFERS)` | 45,678.8 ms | **2.28 ms** (median, new sessions, range 1.93–3.19) |
| Planning time | 0.42 ms | 0.51 ms (median; 1.2–1.3 ms for the very first query after setup) |
| Wall time in `psql`, first run after `setup.sql` on a fresh database | 27,452.8 ms | **5.8–9.2 ms** (across 5 rebuilds) |
| Warm latency, `pgbench` (round trip + plan + execute) | about 25 s | **1.58 ms** (median of 7 rounds) |
| Buffers touched | 5,289,171 (2,427,656 read from outside shared_buffers) | **1,980 (all cache hits)** |
| Heap pages visited | about 5.3 M | **0** (every scan is index-only) |
| JIT compilation | 202 ms | none |

All numbers come from the repository's own `docker-compose.yml` (PostgreSQL 16.16, `shared_buffers=256MB`, `work_mem=16MB`) on a database rebuilt from scratch with `docker compose down -v && docker compose up -d`. Full plans are in [`plans/`](plans/). The scripts that produced every number are in [`bench/`](bench/) and [`tests/`](tests/).

---

## 1. Why the original is slow

The plan in [`plans/original_explain_analyze.txt`](plans/original_explain_analyze.txt) shows where the time goes.

1. **The revenue subquery runs 378 times.** `ORDER BY revenue` needs revenue for every candidate row, so `SubPlan 2` runs once for each of the 378 recent Mumbai customers. The count subquery (`SubPlan 1`) only runs 20 times, after the `LIMIT`.
2. **Every run is a full table scan.** The only indexes are the primary keys. Each revenue run therefore:
   - sequentially scans all 1,000,000 `orders` (7,125 pages) to find one customer's orders: 378 × 7,125 = 2,693,250 page accesses;
   - for the 154 customers that have any, builds a hash and sequentially scans all 2,500,000 `order_items` (15,924 pages): 154 × 15,924 = 2,452,296 page accesses.
3. **`order_items` never stays cached.** At 124 MB it is larger than a quarter of `shared_buffers`, so PostgreSQL reads it through a small ring buffer. 2,427,656 of those 2,452,296 accesses are reads from outside the buffer cache.
4. **`DATE(o.created_at) >= ...` cannot use an index on `created_at`**, because the column is wrapped in a function.
5. **JIT is triggered.** The huge cost estimate turns on JIT compilation, which adds 202 ms on its own.

In total: 5.29 million buffer accesses to return 20 rows.

## 2. The minimum work the answer needs

Before choosing indexes, I worked out the least work any correct plan must do on this data:

- **378** target customers (Mumbai, created on or after 2025-12-02).
- Each needs its delivered orders in the 90-day window: **378 order lookups**. 154 customers have at least one such order, **276** orders in total.
- Each of those orders needs its line items: **276 item lookups** (711 items).
- Revenue must be known for every customer before the top 20 can be chosen, so none of this can be skipped.

The plan below does exactly this. Each step is one B-tree descent with no table access: 6 + 378 × 3 + 276 × 3 + a few ≈ **1,980 buffers**. That is the measured number.

## 3. What I changed

### `setup.sql`: three indexes

```sql
CREATE INDEX idx_customers_city_created_at
    ON customers (city, created_at) INCLUDE (id, name);

CREATE INDEX idx_orders_delivered_customer_created_at
    ON orders (customer_id, created_at) INCLUDE (id)
    WHERE status = 'delivered';

CREATE INDEX idx_order_items_order_id
    ON order_items (order_id) INCLUDE (quantity, unit_price);
```

| Index | Why this shape |
|---|---|
| customers `(city, created_at) INCLUDE (id, name)` | Equality column first, range column second, so the 378 targets are one contiguous range (6 pages). `INCLUDE` holds every output column, so the scan never reads the table. |
| orders `(customer_id, created_at) INCLUDE (id) WHERE status = 'delivered'` | One descent per customer lands on that customer's first order inside the window. The partial predicate keeps only the 70% of rows that are delivered. I also tried putting `created_at` in `INCLUDE` instead of the key (built with `fillfactor = 100`): that was 12% slower, because every lookup then walks the customer's whole two-year history. |
| order_items `(order_id) INCLUDE (quantity, unit_price)` | Exactly the three columns revenue needs, so the scan never reads the 124 MB table. |

None of the indexes depends on the report's literal city or dates. They serve this report for any city and any date window.

**`setup.sql` works however it is executed.** `VACUUM` cannot run inside a transaction block. If a setup file is run with `psql -1`, or sent as a single multi-statement string the way most database drivers send a file, a failing `VACUUM` would roll back every `CREATE INDEX` with it. The query would then fall back to 27 seconds. So the file creates the indexes, runs `ANALYZE`, and issues an explicit `COMMIT` **before** `VACUUM`. I tested all three ways of running it on freshly rebuilt databases:

| How `setup.sql` is run | Indexes | `VACUUM` | Result | Buffers | Heap fetches |
|---|---|---|---|---:|---:|
| `psql -f setup.sql` | created | runs | identical | 1,980 | 0 |
| `psql -1 -f setup.sql` | created | runs (the `COMMIT` ends psql's wrapping transaction) | identical | 1,980 | 0 |
| one multi-statement string | created | refused, harmlessly | identical | 3,284 | 987, until autovacuum runs |

In plain autocommit mode, the safety `COMMIT` prints `WARNING: there is no transaction in progress`. That is expected and harmless.

Why `VACUUM` matters: on a freshly loaded database, autovacuum has not yet run when setup starts. I checked `pg_stat_user_tables.last_autovacuum` on every rebuild. Until the visibility map is set, an index-only scan still has to check the table for every row, which costs 987 extra heap fetches here. `VACUUM` sets the visibility map immediately.

### `query.sql`: one pass, and an index-friendly date test

```sql
SELECT c.id, c.name, c.city, s.delivered_orders, s.revenue
FROM customers c
CROSS JOIN LATERAL (
    SELECT count(*) AS delivered_orders, sum(i.order_total) AS revenue
    FROM orders o
    LEFT JOIN LATERAL (
        SELECT sum(oi.quantity * oi.unit_price) AS order_total
        FROM order_items oi WHERE oi.order_id = o.id
    ) i ON true
    WHERE o.customer_id = c.id
      AND o.status = 'delivered'
      AND o.created_at >= DATE '2026-01-01' - 90
) s
WHERE c.city = 'Mumbai'
  AND c.created_at >= TIMESTAMP '2026-01-01' - INTERVAL '30 days'
ORDER BY s.revenue DESC NULLS LAST, c.id
LIMIT 20;
```

- **The date test is rewritten to use the index.** `DATE(o.created_at) >= DATE '2026-01-01' - 90` became `o.created_at >= DATE '2026-01-01' - 90`. The literals are the original ones, so the 90-day window is defined exactly as before.
- **One pass over each customer's orders produces both numbers.** The per-order item total sits in its own `LATERAL`, so `count(*)` still counts **orders**, not order lines.
- **No `COALESCE`.** An aggregate with no `GROUP BY` always returns one row, so `delivered_orders` is `0`, not NULL, for customers without orders, exactly as in the original subquery.

## 4. Why the results are exactly the same

### The reasoning

| Property | Original | Optimized | Why they agree |
|---|---|---|---|
| Date window | `DATE(created_at) >= d` | `created_at >= d` | `created_at` is `timestamp without time zone`, and `DATE()` truncates it to the day. So `DATE(t) >= d` holds exactly when `t >= d 00:00:00`. That includes `'infinity'` (`DATE('infinity') = 'infinity'`) and `'-infinity'`. `created_at` is `NOT NULL`. |
| `delivered_orders` | `COUNT(*)` of matching orders, type `bigint` | `count(*)` over the same orders, one row per order | Items are summed inside their own `LATERAL`, so the order count never multiplies by item count. |
| `revenue` | `SUM` over the order × items join; NULL if there are no items | sum of per-order sums; NULL if every order has no items | `SUM` skips NULLs, and a sum of only NULLs is NULL. Type `numeric`, same scale. |
| Ordering | `revenue DESC NULLS LAST, c.id` | the same | `c.id` is unique, so the order is total and deterministic, ties included. |
| Columns | `id, name, city, delivered_orders, revenue` | the same names and types | |

### The tests ([`tests/`](tests/))

Matching the original on the shipped data is not enough. Two of the three deliberately broken queries described below still return the correct 20 rows on the shipped data.

[`tests/difftest.sh`](tests/difftest.sh) runs the **original** and the **optimized** query in the same transaction, after loading [`tests/fixtures.sql`](tests/fixtures.sql). It then rolls back, so nothing is ever written. It covers 3 scenarios × 3 random seeds × {with `LIMIT 20`, without `LIMIT`} = **18 comparisons**, and the psql output must be **byte-identical**: values, NULLs, numeric scale, column headers and row order.

The fixtures add:

- orders **exactly at** the 90-day cutoff, **1 microsecond before** it, and 1 microsecond after it; the same for the 30-day customer cutoff;
- `'infinity'` and `'-infinity'` timestamps, for both customers and orders;
- statuses that look like `'delivered'` but are not (`'Delivered'`, `'delivered '`), and cities `'mumbai'` and `'Mumbai '`;
- delivered orders with **no items**, items with quantity or price `0`, and the largest `numeric(10,2)` prices;
- two customers with **exactly equal revenue** at the top of the ranking, so the tie-break decides;
- scenario 2: almost no target customer has delivered orders, so `0.00` revenue and NULL-revenue rows must sort correctly into the top 20;
- scenario 3: items deleted from many orders, giving `delivered_orders > 0` with `revenue` NULL.

**The test suite is checked against itself.** [`tests/broken/`](tests/broken/) holds three plausible-looking wrong rewrites:

| Wrong rewrite | Matches the shipped 20 rows? | `difftest.sh` |
|---|:---:|---|
| `>` instead of `>=` on the date cutoff | **yes** | fails 17 of 18 |
| counting order lines instead of orders | no | fails 18 of 18 |
| `COALESCE(revenue, 0)` | **yes** | fails 12 of 18 |

The optimized query passes **18 of 18**.

**The same query must also hold for other parameters.** [`tests/sweep.sh`](tests/sweep.sh) takes the shipped `query.sql` and `challenge/slow_report.sql` themselves and turns their four literals (`'Mumbai'`, `INTERVAL '30 days'`, `DATE '2026-01-01' - 90`, `LIMIT 20`) into psql variables. It refuses to run if any literal is missing, so it can never quietly sweep a fixed query. It then compares both queries, byte for byte, for every combination of:

- **city**, 11 values: the 8 real cities, the look-alikes `'mumbai'` and `'Mumbai '`, and a city with no customers;
- **customer window**, 7 values: `0 days`, `1 day`, `7 days`, `30 days`, `90 days`, `1 year`, `10 years` (all customers);
- **order window**, 7 values: −1, 0, 1, 30, 90, 365 and 1,000 days (−1 puts the cutoff after every finite order date, 1,000 days before the first one);
- **limit**, 3 values: `20`, `1`, `ALL`.

That is 1,617 cases per dataset, run on 4 datasets: the challenge data as shipped, and the challenge data plus each of the 3 fixture scenarios above. Every dataset runs in one rolled-back transaction.

| Query | Cases | Identical | Notes |
|---|---:|---:|---|
| optimized `query.sql` | 6,468 | **6,468** | 882 cases return no rows; 3,374 have NULL revenue in the output |
| `>` instead of `>=` | 6,468 | 6,254 | fails 214 cases, **3 of them on the unmodified challenge data** |
| counting order lines | 6,468 | 2,424 | fails 4,044 cases |
| `COALESCE(revenue, 0)` | 6,468 | 3,086 | fails 3,382 cases |

A full sweep takes about 10 minutes; `sweep.sh <query> base` runs only the shipped data, in about 2.5 minutes.

## 5. What else I measured, and why it is not in the solution

After this rewrite, nearly all remaining time goes on index lookups. I measured the cost of each part with `pgbench`, warm, as the difference between stripped-down queries:

- 378 orders lookups: **+0.52 ms** (1.37 µs each);
- 276 item lookups: **+0.43 ms** (1.56 µs each);
- `numeric` multiply and sum over 711 items: **+0.2–0.3 ms**;
- round trip 0.06 ms, plus parse and plan 0.2 ms.

The cost of a lookup is mostly the work of restarting an index scan, not the pages it reads. A 2-level, date-bounded orders index cut the orders buffers from 1,135 to 759 and saved no measurable time. So I tested every way I could think of to make lookups cheaper or fewer:

| Idea | Measured result | Verdict |
|---|---|---|
| Hash index on `order_items(order_id)` (1 bucket page instead of 3 B-tree pages) | 2,135 buffers, because the table must be visited for every row; slower | rejected |
| Batched lookups: `= ANY(ARRAY(...))` for orders and items in two scans | 1.81 ms vs 1.64 ms; PostgreSQL 16 still descends once per array element | rejected |
| Global `GROUP BY` / CTE rewrites | 1.9–2.1 ms vs 1.64 ms | rejected |
| Keeping the original two-subquery shape (only the date fix) | 1.64 ms, a tie, but it reads orders twice for the final 20 rows | not chosen |
| `created_at` in `INCLUDE` instead of the key | 1.84 ms: reads the customer's whole history every time | rejected |
| Expression index storing `quantity * unit_price` | 1.67 ms vs 1.54 ms on the same indexes | rejected |
| `pg_prewarm` of the new indexes in `setup.sql` | first run 1.2 ms faster, the next run 1.4 ms slower | rejected |
| Index limited to the report's date window: `... WHERE status = 'delivered' AND created_at >= '2025-10-03'` | 430 pages instead of 3,465; 4–10% lower warm latency across three experiments; first-run difference lost in noise | see below |

**The date-bounded index.** This is the one variant that was consistently faster. Results stay correct for any parameters, because PostgreSQL only uses a partial index when the query's own filter guarantees it applies. I left it out anyway: the gain is under 0.15 ms, and the index serves only windows starting on or after 2025-10-03. A report with an earlier start date would not use it and would fall back to a plan as slow as the original, unless the general index also exists. Keeping both indexes gives the speed and the safety, at the cost of a fourth index on `orders`.

**The first query in a new session.** In a brand-new session this query costs about 3.6 ms instead of 1.6 ms, on top of about 1.9 ms to connect. The extra comes from loading table and index metadata (0.65 ms), cold planning (0.8 ms), and execution in a fresh process (2.2 ms instead of 1.35 ms). The very first run after `setup.sql` also reads the new index pages into the buffer cache, because `CREATE INDEX` writes them straight to disk. That is why it takes 5.8–9.2 ms. Any index-based solution pays these costs, so I report the first-run, new-session and warm numbers rather than only the best one.

## 6. Reproduce

From the `participants/` directory:

```bash
# Rebuild the database from scratch, time the original, apply setup.sql, check query.sql (output must be identical)
bash submissions/arnav020_53644/bench/fresh_verify.sh file --original
# The same with the other two ways of running setup.sql
bash submissions/arnav020_53644/bench/fresh_verify.sh single_txn
bash submissions/arnav020_53644/bench/fresh_verify.sh one_string
bash submissions/arnav020_53644/bench/fresh_verify.sh file          # leave the database in the normal state

# 18 byte-identical comparisons against the original on adversarial data (always rolled back)
bash submissions/arnav020_53644/tests/difftest.sh
# The suite must fail on known-wrong rewrites
bash submissions/arnav020_53644/tests/difftest.sh submissions/arnav020_53644/tests/broken/b1_boundary.sql
# 6,468 byte-identical comparisons over cities, date windows and limits (about 10 minutes; always rolled back)
bash submissions/arnav020_53644/tests/sweep.sh

# Warm and new-session latency
bash submissions/arnav020_53644/bench/latency.sh 7
```

Everything runs through `docker compose exec`, so it needs only Docker and bash. `fresh_verify.sh` runs `docker compose down -v`, which deletes the local challenge volume before rebuilding it.

## Files

| File | Contents |
|---|---|
| `setup.sql` | three indexes, `ANALYZE`, `COMMIT`, `VACUUM` |
| `query.sql` | the optimized query |
| `plans/original_explain_analyze.txt` | `EXPLAIN (ANALYZE, BUFFERS, VERBOSE, SETTINGS)` of the original |
| `plans/optimized_explain_analyze.txt` | the same for the optimized query, on a freshly rebuilt database |
| `expected/original_top20.txt` | the original query's output, used by `fresh_verify.sh` |
| `tests/difftest.sh`, `tests/fixtures.sql` | differential tests against the original |
| `tests/sweep.sh` | the same queries compared over 1,617 parameter combinations on 4 datasets |
| `tests/broken/*.sql` | known-wrong rewrites that the tests must catch |
| `bench/fresh_verify.sh`, `bench/latency.sh` | the measurements in this document |
