-- SHOPRUSH DATA GENERATION

SELECT setseed(0.42);

-- 1. GENERATE 100,000 CUSTOMERS
INSERT INTO customers (name, email, city, created_at)
SELECT
    'Customer ' || g,
    'user' || g || '@shoprush.test',

    (ARRAY[
        'Mumbai',
        'Delhi',
        'Bengaluru',
        'Pune',
        'Chennai',
        'Hyderabad',
        'Kolkata',
        'Ahmedabad'
    ])[1 + floor(random() * 8)::int],

    TIMESTAMP '2026-01-01'
        - make_interval(days => (random() * 900)::int)

FROM generate_series(1, 100000) g;


-- 2. GENERATE 5,000 PRODUCTS
-- ==========================================

INSERT INTO products (name, category, price)
SELECT
    'Product ' || g,

    (ARRAY[
        'Electronics',
        'Fashion',
        'Home',
        'Books',
        'Beauty',
        'Sports',
        'Toys',
        'Grocery',
        'Garden',
        'Auto'
    ])[1 + floor(random() * 10)::int],

    round((100 + random() * 4900)::numeric, 2)

FROM generate_series(1, 5000) g;

-- 3. GENERATE 1,000,000 ORDERS
-- ==========================================
INSERT INTO orders (customer_id, status, created_at)
SELECT
    1 + floor(100000 * power(random(), 3))::int,

    CASE
        WHEN r < 0.70 THEN 'delivered'
        WHEN r < 0.85 THEN 'shipped'
        WHEN r < 0.95 THEN 'pending'
        ELSE 'cancelled'
    END,

    TIMESTAMP '2026-01-01'
        - make_interval(
            days => (random() * 730)::int,
            mins => (random() * 1440)::int
        )

FROM (
    SELECT random() AS r
    FROM generate_series(1, 1000000)
) s;


-- ==========================================
-- 4. GENERATE APPROXIMATELY 2.5M ORDER ITEMS
-- ==========================================

INSERT INTO order_items (
    order_id,
    product_id,
    quantity,
    unit_price
)
SELECT
    o.id,

    1 + floor(5000 * power(random(), 2))::int,

    1 + floor(random() * 3)::int,

    round((100 + random() * 4900)::numeric, 2)

FROM orders o
JOIN generate_series(1, 4) AS gs(n)
    ON gs.n <= 1 + (o.id % 4);
