-- Covering index for customer city + created_at filtering (enables Index-Only Scan)
CREATE INDEX IF NOT EXISTS idx_customers_city_created_at
    ON customers (city, created_at)
    INCLUDE (id, name);

-- Partial covering index for delivered orders by customer and timestamp range
CREATE INDEX IF NOT EXISTS idx_orders_delivered_customer_created_at
    ON orders (customer_id, created_at)
    INCLUDE (id)
    WHERE status = 'delivered';

-- Covering index on order_items(order_id) for Index-Only aggregation of line items
CREATE INDEX IF NOT EXISTS idx_order_items_order_id_cov
    ON order_items (order_id)
    INCLUDE (quantity, unit_price);

-- Refresh planner statistics after index creation
ANALYZE customers;
ANALYZE orders;
ANALYZE order_items;
