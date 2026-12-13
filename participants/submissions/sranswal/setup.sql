-- Covering index for filtering Mumbai customers by created_at
CREATE INDEX IF NOT EXISTS idx_customers_city_created
    ON customers (city, created_at)
    INCLUDE (id, name);

-- Partial covering index for delivered orders by customer_id and created_at
CREATE INDEX IF NOT EXISTS idx_orders_cust_created_delivered
    ON orders (customer_id, created_at)
    INCLUDE (id)
    WHERE status = 'delivered';

-- Covering index for order_items lookup by order_id
CREATE INDEX IF NOT EXISTS idx_order_items_order_id_inc
    ON order_items (order_id)
    INCLUDE (quantity, unit_price);

ANALYZE customers;
ANALYZE orders;
ANALYZE order_items;
