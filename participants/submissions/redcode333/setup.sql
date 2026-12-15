-- =====================================================================
-- ShopRush #04 - setup.sql
-- Builds a small, always-correct rollup of delivered orders per customer
-- per day, kept in sync by triggers, plus the indexes the report needs.
-- Safe to run on a fresh copy of the database with plain `psql -f`.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Indexes on the base tables
--    order_items(order_id): the triggers look up an order's items with it
--    (order_items had no index on order_id at all).
--    The other two serve query_live.sql, the version without the rollup.
-- ---------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS customers_city_created_idx
    ON customers (city, created_at) INCLUDE (id, name);

CREATE INDEX IF NOT EXISTS orders_delivered_cust_created_idx
    ON orders (customer_id, created_at) INCLUDE (id)
    WHERE status = 'delivered';

CREATE INDEX IF NOT EXISTS order_items_order_cover_idx
    ON order_items (order_id) INCLUDE (quantity, unit_price);

-- ---------------------------------------------------------------------
-- 2. The rollup: one row per (customer, calendar day) of DELIVERED orders.
--    "day" is created_at::date - exactly what the original DATE(created_at)
--    filter compares, so any day cutoff gives the same rows as the original.
--    city / customer_created_at are copied from customers so the report can
--    find "Mumbai customers created since X" in ONE index range scan,
--    instead of 378 separate lookups.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS delivered_daily (
    customer_id          int       NOT NULL,
    day                  date      NOT NULL,
    city                 text,                  -- NULL if no such customer row
    customer_created_at  timestamp,             -- NULL if no such customer row
    orders               int       NOT NULL,    -- delivered orders that day
    items                int       NOT NULL,    -- their order_items rows
    revenue              numeric   NOT NULL,    -- SUM(quantity * unit_price)
    PRIMARY KEY (customer_id, day)
);

TRUNCATE delivered_daily;
INSERT INTO delivered_daily
SELECT o.customer_id,
       o.created_at::date,
       c.city,
       c.created_at,
       count(*),
       coalesce(sum(i.n), 0),
       coalesce(sum(i.rev), 0)
FROM orders o
LEFT JOIN customers c ON c.id = o.customer_id
LEFT JOIN (
    SELECT order_id, count(*) AS n, sum(quantity * unit_price) AS rev
    FROM order_items
    GROUP BY order_id
) i ON i.order_id = o.id
WHERE o.status = 'delivered'
GROUP BY o.customer_id, o.created_at::date, c.city, c.created_at;

CREATE INDEX IF NOT EXISTS delivered_daily_report_idx
    ON delivered_daily (city, customer_created_at, day)
    INCLUDE (customer_id, orders, items, revenue);

-- ---------------------------------------------------------------------
-- 3. Keeping the rollup exact on every INSERT / UPDATE / DELETE.
--    * Statement-level triggers with transition tables: one pass per
--      statement, so a 1M-row bulk load is one set-based upsert.
--    * Every change is applied as a signed delta (+ for new row versions,
--      - for old ones; an UPDATE is "remove old version, add new one").
--      Deltas are additive, so concurrent writers never overwrite each other.
--    * Rows that drop to zero are kept: they add 0 to every sum, so the
--      report is unaffected and writers avoid an extra DELETE.
--    * Advisory locks (orders hashed into 1024 buckets) serialise an order
--      and its items being written by two transactions at the same moment;
--      without them each could miss the other's uncommitted row.
-- ---------------------------------------------------------------------

CREATE OR REPLACE FUNCTION dd_orders_ins()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(424204, b)
    FROM (SELECT DISTINCT id % 1024 AS b FROM new_rows ORDER BY 1) s;
    INSERT INTO delivered_daily AS t
        (customer_id, day, city, customer_created_at, orders, items, revenue)
    SELECT d.customer_id, d.day, c.city, c.created_at,
           sum(d.orders), sum(d.items), sum(d.revenue)
    FROM (
        SELECT r.customer_id, r.created_at::date AS day, 1 AS orders,
               1 * coalesce(i.n, 0) AS items, 1 * coalesce(i.rev, 0) AS revenue
        FROM new_rows r
        LEFT JOIN LATERAL (SELECT count(*) AS n, sum(quantity * unit_price) AS rev
                           FROM order_items WHERE order_id = r.id) i ON true
        WHERE r.status = 'delivered'
    ) d
    LEFT JOIN customers c ON c.id = d.customer_id
    GROUP BY d.customer_id, d.day, c.city, c.created_at
    ORDER BY d.customer_id, d.day                      -- fixed lock order
    ON CONFLICT (customer_id, day) DO UPDATE
        SET orders  = t.orders  + EXCLUDED.orders,
            items   = t.items   + EXCLUDED.items,
            revenue = t.revenue + EXCLUDED.revenue;
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION dd_orders_del()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(424204, b)
    FROM (SELECT DISTINCT id % 1024 AS b FROM old_rows ORDER BY 1) s;
    INSERT INTO delivered_daily AS t
        (customer_id, day, city, customer_created_at, orders, items, revenue)
    SELECT d.customer_id, d.day, c.city, c.created_at,
           sum(d.orders), sum(d.items), sum(d.revenue)
    FROM (
        SELECT r.customer_id, r.created_at::date AS day, -1 AS orders,
               -1 * coalesce(i.n, 0) AS items, -1 * coalesce(i.rev, 0) AS revenue
        FROM old_rows r
        LEFT JOIN LATERAL (SELECT count(*) AS n, sum(quantity * unit_price) AS rev
                           FROM order_items WHERE order_id = r.id) i ON true
        WHERE r.status = 'delivered'
    ) d
    LEFT JOIN customers c ON c.id = d.customer_id
    GROUP BY d.customer_id, d.day, c.city, c.created_at
    ORDER BY d.customer_id, d.day                      -- fixed lock order
    ON CONFLICT (customer_id, day) DO UPDATE
        SET orders  = t.orders  + EXCLUDED.orders,
            items   = t.items   + EXCLUDED.items,
            revenue = t.revenue + EXCLUDED.revenue;
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION dd_orders_upd()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    -- Nothing the report depends on changed (e.g. UPDATE of other columns)?
    IF NOT EXISTS (SELECT id, customer_id, status, created_at FROM old_rows EXCEPT ALL SELECT id, customer_id, status, created_at FROM new_rows) THEN
        RETURN NULL;
    END IF;
    PERFORM pg_advisory_xact_lock(424204, b)
    FROM (SELECT DISTINCT id % 1024 AS b FROM (SELECT id FROM old_rows UNION SELECT id FROM new_rows) u ORDER BY 1) s;
    INSERT INTO delivered_daily AS t
        (customer_id, day, city, customer_created_at, orders, items, revenue)
    SELECT d.customer_id, d.day, c.city, c.created_at,
           sum(d.orders), sum(d.items), sum(d.revenue)
    FROM (
        SELECT r.customer_id, r.created_at::date AS day, -1 AS orders,
               -1 * coalesce(i.n, 0) AS items, -1 * coalesce(i.rev, 0) AS revenue
        FROM old_rows r
        LEFT JOIN LATERAL (SELECT count(*) AS n, sum(quantity * unit_price) AS rev
                           FROM order_items WHERE order_id = r.id) i ON true
        WHERE r.status = 'delivered'
        UNION ALL
        SELECT r.customer_id, r.created_at::date AS day, 1 AS orders,
               1 * coalesce(i.n, 0) AS items, 1 * coalesce(i.rev, 0) AS revenue
        FROM new_rows r
        LEFT JOIN LATERAL (SELECT count(*) AS n, sum(quantity * unit_price) AS rev
                           FROM order_items WHERE order_id = r.id) i ON true
        WHERE r.status = 'delivered'
    ) d
    LEFT JOIN customers c ON c.id = d.customer_id
    GROUP BY d.customer_id, d.day, c.city, c.created_at
    ORDER BY d.customer_id, d.day                      -- fixed lock order
    ON CONFLICT (customer_id, day) DO UPDATE
        SET orders  = t.orders  + EXCLUDED.orders,
            items   = t.items   + EXCLUDED.items,
            revenue = t.revenue + EXCLUDED.revenue;
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION dd_items_ins()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(424204, b)
    FROM (SELECT DISTINCT order_id % 1024 AS b FROM new_rows ORDER BY 1) s;
    INSERT INTO delivered_daily AS t
        (customer_id, day, city, customer_created_at, orders, items, revenue)
    SELECT d.customer_id, d.day, c.city, c.created_at,
           sum(d.orders), sum(d.items), sum(d.revenue)
    FROM (
        SELECT o.customer_id, o.created_at::date AS day, 0 AS orders,
               1 * s.n AS items, 1 * s.rev AS revenue
        FROM (SELECT order_id, count(*) AS n, sum(quantity * unit_price) AS rev
              FROM new_rows GROUP BY order_id) s
        JOIN orders o ON o.id = s.order_id AND o.status = 'delivered'
    ) d
    LEFT JOIN customers c ON c.id = d.customer_id
    GROUP BY d.customer_id, d.day, c.city, c.created_at
    ORDER BY d.customer_id, d.day                      -- fixed lock order
    ON CONFLICT (customer_id, day) DO UPDATE
        SET orders  = t.orders  + EXCLUDED.orders,
            items   = t.items   + EXCLUDED.items,
            revenue = t.revenue + EXCLUDED.revenue;
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION dd_items_del()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(424204, b)
    FROM (SELECT DISTINCT order_id % 1024 AS b FROM old_rows ORDER BY 1) s;
    INSERT INTO delivered_daily AS t
        (customer_id, day, city, customer_created_at, orders, items, revenue)
    SELECT d.customer_id, d.day, c.city, c.created_at,
           sum(d.orders), sum(d.items), sum(d.revenue)
    FROM (
        SELECT o.customer_id, o.created_at::date AS day, 0 AS orders,
               -1 * s.n AS items, -1 * s.rev AS revenue
        FROM (SELECT order_id, count(*) AS n, sum(quantity * unit_price) AS rev
              FROM old_rows GROUP BY order_id) s
        JOIN orders o ON o.id = s.order_id AND o.status = 'delivered'
    ) d
    LEFT JOIN customers c ON c.id = d.customer_id
    GROUP BY d.customer_id, d.day, c.city, c.created_at
    ORDER BY d.customer_id, d.day                      -- fixed lock order
    ON CONFLICT (customer_id, day) DO UPDATE
        SET orders  = t.orders  + EXCLUDED.orders,
            items   = t.items   + EXCLUDED.items,
            revenue = t.revenue + EXCLUDED.revenue;
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION dd_items_upd()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    -- Nothing the report depends on changed (e.g. UPDATE of other columns)?
    IF NOT EXISTS (SELECT order_id, quantity, unit_price FROM old_rows EXCEPT ALL SELECT order_id, quantity, unit_price FROM new_rows) THEN
        RETURN NULL;
    END IF;
    PERFORM pg_advisory_xact_lock(424204, b)
    FROM (SELECT DISTINCT order_id % 1024 AS b FROM (SELECT order_id FROM old_rows UNION SELECT order_id FROM new_rows) u ORDER BY 1) s;
    INSERT INTO delivered_daily AS t
        (customer_id, day, city, customer_created_at, orders, items, revenue)
    SELECT d.customer_id, d.day, c.city, c.created_at,
           sum(d.orders), sum(d.items), sum(d.revenue)
    FROM (
        SELECT o.customer_id, o.created_at::date AS day, 0 AS orders,
               -1 * s.n AS items, -1 * s.rev AS revenue
        FROM (SELECT order_id, count(*) AS n, sum(quantity * unit_price) AS rev
              FROM old_rows GROUP BY order_id) s
        JOIN orders o ON o.id = s.order_id AND o.status = 'delivered'
        UNION ALL
        SELECT o.customer_id, o.created_at::date AS day, 0 AS orders,
               1 * s.n AS items, 1 * s.rev AS revenue
        FROM (SELECT order_id, count(*) AS n, sum(quantity * unit_price) AS rev
              FROM new_rows GROUP BY order_id) s
        JOIN orders o ON o.id = s.order_id AND o.status = 'delivered'
    ) d
    LEFT JOIN customers c ON c.id = d.customer_id
    GROUP BY d.customer_id, d.day, c.city, c.created_at
    ORDER BY d.customer_id, d.day                      -- fixed lock order
    ON CONFLICT (customer_id, day) DO UPDATE
        SET orders  = t.orders  + EXCLUDED.orders,
            items   = t.items   + EXCLUDED.items,
            revenue = t.revenue + EXCLUDED.revenue;
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION dd_customers_ins()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE delivered_daily t SET city = n.city, customer_created_at = n.created_at
    FROM new_rows n WHERE t.customer_id = n.id;
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION dd_customers_del()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE delivered_daily t SET city = NULL, customer_created_at = NULL
    FROM old_rows o WHERE t.customer_id = o.id;
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION dd_customers_upd()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    -- Nothing the report depends on changed (e.g. UPDATE of other columns)?
    IF NOT EXISTS (SELECT id, city, created_at FROM old_rows EXCEPT ALL SELECT id, city, created_at FROM new_rows) THEN
        RETURN NULL;
    END IF;
    UPDATE delivered_daily t SET city = NULL, customer_created_at = NULL
    FROM old_rows o
    WHERE t.customer_id = o.id AND NOT EXISTS (SELECT 1 FROM new_rows n WHERE n.id = o.id);
    UPDATE delivered_daily t SET city = n.city, customer_created_at = n.created_at
    FROM new_rows n
    WHERE t.customer_id = n.id
      AND (t.city, t.customer_created_at) IS DISTINCT FROM (n.city, n.created_at);
    RETURN NULL;
END $$;

DROP TRIGGER IF EXISTS dd_orders_ins ON orders;
DROP TRIGGER IF EXISTS dd_orders_upd ON orders;
DROP TRIGGER IF EXISTS dd_orders_del ON orders;
CREATE TRIGGER dd_orders_ins AFTER INSERT ON orders
    REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION dd_orders_ins();
CREATE TRIGGER dd_orders_upd AFTER UPDATE ON orders
    REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION dd_orders_upd();
CREATE TRIGGER dd_orders_del AFTER DELETE ON orders
    REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION dd_orders_del();

DROP TRIGGER IF EXISTS dd_items_ins ON order_items;
DROP TRIGGER IF EXISTS dd_items_upd ON order_items;
DROP TRIGGER IF EXISTS dd_items_del ON order_items;
CREATE TRIGGER dd_items_ins AFTER INSERT ON order_items
    REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION dd_items_ins();
CREATE TRIGGER dd_items_upd AFTER UPDATE ON order_items
    REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION dd_items_upd();
CREATE TRIGGER dd_items_del AFTER DELETE ON order_items
    REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION dd_items_del();

DROP TRIGGER IF EXISTS dd_customers_ins ON customers;
DROP TRIGGER IF EXISTS dd_customers_upd ON customers;
DROP TRIGGER IF EXISTS dd_customers_del ON customers;
CREATE TRIGGER dd_customers_ins AFTER INSERT ON customers
    REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION dd_customers_ins();
CREATE TRIGGER dd_customers_upd AFTER UPDATE ON customers
    REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION dd_customers_upd();
CREATE TRIGGER dd_customers_del AFTER DELETE ON customers
    REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION dd_customers_del();

-- ---------------------------------------------------------------------
-- 4. Statistics + visibility map (so the scans are true index-only scans).
--    COMMIT first so a single-transaction run keeps everything above even
--    if VACUUM is refused; in normal autocommit mode it only prints a warning.
-- ---------------------------------------------------------------------
ANALYZE customers;
ANALYZE orders;
ANALYZE order_items;
ANALYZE delivered_daily;
COMMIT;
VACUUM (ANALYZE) delivered_daily;
VACUUM (ANALYZE) customers;
VACUUM (ANALYZE) orders;        -- only needed by query_live.sql
VACUUM (ANALYZE) order_items;   -- only needed by query_live.sql
