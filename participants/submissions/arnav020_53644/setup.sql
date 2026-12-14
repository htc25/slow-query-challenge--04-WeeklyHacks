-- ShopRush report: supporting indexes (no schema or data changes)

-- 1) Target customers: equality on city, range on created_at; INCLUDE makes it index-only.
CREATE INDEX IF NOT EXISTS idx_customers_city_created_at
    ON customers (city, created_at) INCLUDE (id, name);

-- 2) A customer's delivered orders inside a date range: one descent, then a short range scan.
CREATE INDEX IF NOT EXISTS idx_orders_delivered_customer_created_at
    ON orders (customer_id, created_at) INCLUDE (id)
    WHERE status = 'delivered';

-- 3) Line items of one order, with the two columns the revenue needs.
CREATE INDEX IF NOT EXISTS idx_order_items_order_id
    ON order_items (order_id) INCLUDE (quantity, unit_price);

ANALYZE customers;
ANALYZE orders;
ANALYZE order_items;

-- Make the indexes durable before VACUUM: VACUUM cannot run inside a transaction block,
-- so if this file is run with psql -1 or as one multi-statement string, the indexes are
-- already committed and only the VACUUM below is skipped.
-- With plain `psql -f` (autocommit) this prints "WARNING: there is no transaction in progress"; that is expected.
COMMIT;

-- Set the visibility map so the index-only scans never visit the heap.
VACUUM (ANALYZE) customers, orders, order_items;
