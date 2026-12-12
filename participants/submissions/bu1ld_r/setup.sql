-- Indexes for the three lookups the report makes. Each one holds every column the query reads
-- from its table, so all three become index-only scans (no visits to the table itself).

-- 1. The report's customers: city = 'Mumbai' AND created_at >= ...
CREATE INDEX IF NOT EXISTS customers_city_created_at_idx
    ON customers (city, created_at) INCLUDE (id, name);

-- 2. One customer's delivered orders since a date. Partial: only delivered orders are indexed,
--    which keeps the index at about 70% of the table's rows.
CREATE INDEX IF NOT EXISTS orders_delivered_customer_created_at_idx
    ON orders (customer_id, created_at) INCLUDE (id)
    WHERE status = 'delivered';

-- 3. One order's line items, with the two columns revenue needs.
--    order_items.order_id had no index at all before.
CREATE INDEX IF NOT EXISTS order_items_order_id_idx
    ON order_items (order_id) INCLUDE (quantity, unit_price);
