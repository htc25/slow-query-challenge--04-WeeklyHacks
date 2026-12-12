-- 1) Driving set: Mumbai customers created in the last 30 days.
--    (city, created_at) gives a range scan; INCLUDE(id, name) makes it index-only.
CREATE INDEX IF NOT EXISTS idx_customers_city_created
    ON customers (city, created_at) INCLUDE (id, name);

-- 2) Per-customer delivered orders in the date window.
--    Partial index only stores 'delivered' rows (~70% of the table),
--    keyed by (customer_id, created_at) so the lookup is a tight range scan,
--    INCLUDE(id) so we never touch the orders heap.
CREATE INDEX IF NOT EXISTS idx_orders_delivered_cust_created
    ON orders (customer_id, created_at) INCLUDE (id)
    WHERE status = 'delivered';

-- 3) Line items per order, covering the revenue columns -> index-only scan.
CREATE INDEX IF NOT EXISTS idx_order_items_order_cover
    ON order_items (order_id) INCLUDE (quantity, unit_price);

-- Planner statistics (transaction-safe).
ANALYZE customers;
ANALYZE orders;
ANALYZE order_items;

-- Make the indexes permanent before VACUUM. If this file is run inside a single
-- transaction (psql -1 / --single-transaction), VACUUM would fail there and roll back
-- everything above; committing first means the indexes always survive.
-- In normal autocommit mode this COMMIT just prints a harmless warning.
COMMIT;

-- Set the visibility map so the scans are true index-only scans (Heap Fetches: 0).
-- This is a speed bonus, not a requirement: without it the query still runs in ~3-4 ms.
VACUUM customers;
VACUUM orders;
VACUUM order_items;
