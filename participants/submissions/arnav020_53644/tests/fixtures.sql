-- Adversarial fixtures. Run inside BEGIN ... ROLLBACK only. :seed and :scenario are psql variables.
SELECT setseed(:seed);

-- New Mumbai customers on and around the 30-day customer boundary (2025-12-02 00:00:00)
INSERT INTO customers (name, email, city, created_at)
SELECT 'Edge ' || g, 'edge' || g || '@t.test',
       (ARRAY['Mumbai','Mumbai','Mumbai','Delhi','mumbai','Mumbai '])[1 + (g % 6)],
       (ARRAY[TIMESTAMP '2025-12-02 00:00:00', TIMESTAMP '2025-12-01 23:59:59.999999',
              TIMESTAMP '2025-12-02 00:00:00.000001', TIMESTAMP '2025-12-31 23:59:59.999999',
              TIMESTAMP '2026-01-01 00:00:00', (ARRAY[TIMESTAMP '2027-06-01', TIMESTAMP 'infinity'])[1 + (g % 2)]])[1 + (g % 6)]
         + CASE WHEN g > 60 THEN make_interval(secs => floor(random() * 2592000)) ELSE INTERVAL '0' END
FROM generate_series(1, 120) g;

-- Orders for edge customers and for existing target customers, on and around the 90-day order boundary
INSERT INTO orders (customer_id, status, created_at)
SELECT cid,
       (ARRAY['delivered','delivered','delivered','Delivered','delivered ','shipped','pending','cancelled'])[1 + floor(random() * 8)::int],
       (ARRAY[TIMESTAMP '2025-10-03 00:00:00', TIMESTAMP '2025-10-02 23:59:59.999999',
              TIMESTAMP '2025-10-03 00:00:00.000001', TIMESTAMP '2025-12-31 23:59:59.999999',
              TIMESTAMP '2026-02-01', TIMESTAMP '2024-01-01'])[1 + floor(random() * 6)::int]
FROM (SELECT id AS cid FROM customers
      WHERE (name LIKE 'Edge %') OR (city = 'Mumbai' AND created_at >= TIMESTAMP '2025-12-02' AND random() < 0.3)) s,
     generate_series(1, 1 + floor(random() * 4)::int);

-- Special timestamp values: +/-infinity orders for target customers (DATE(ts) vs ts comparison must agree)
INSERT INTO orders (customer_id, status, created_at)
SELECT id, 'delivered', (ARRAY[TIMESTAMP 'infinity', TIMESTAMP '-infinity'])[1 + (id % 2)]
FROM customers WHERE city = 'Mumbai' AND created_at >= TIMESTAMP '2025-12-02' AND random() < 0.15;

-- Items for most (not all) new orders: some orders keep zero items (revenue must stay NULL for them)
INSERT INTO order_items (order_id, product_id, quantity, unit_price)
SELECT o.id, 1, (ARRAY[0,1,2,3,1000000])[1 + floor(random() * 5)::int],
       (ARRAY[0.00, 0.01, 99999999.99, 123.45, 4999.99])[1 + floor(random() * 5)::int]
FROM orders o, generate_series(1, 1 + floor(random() * 3)::int)
WHERE o.id > 1000000 AND random() < 0.75;

-- Exact revenue ties between two fresh target customers (tie-break must be c.id)
WITH t AS (
  INSERT INTO customers (name, email, city, created_at)
  VALUES ('Tie A', 'ta@t.test', 'Mumbai', '2025-12-20'), ('Tie B', 'tb@t.test', 'Mumbai', '2025-12-21')
  RETURNING id),
o AS (
  INSERT INTO orders (customer_id, status, created_at)
  SELECT id, 'delivered', TIMESTAMP '2025-11-15' FROM t RETURNING id)
INSERT INTO order_items (order_id, product_id, quantity, unit_price)
SELECT id, 1, 1000, 99999999.99 FROM o;

-- Scenario 2: make NULL rows decide the ordering (only ~1 in 40 target customers keeps delivered orders)
UPDATE orders SET status = 'pending'
WHERE :scenario = 2 AND status = 'delivered' AND customer_id % 40 <> 0 AND customer_id IN (
  SELECT id FROM customers WHERE city = 'Mumbai' AND created_at >= TIMESTAMP '2025-12-02');

-- Scenario 3: delete items of top customers' orders (delivered orders with no items => NULL revenue, count > 0)
DELETE FROM order_items WHERE :scenario = 3 AND order_id IN (
  SELECT o.id FROM orders o JOIN customers c ON c.id = o.customer_id
  WHERE c.city = 'Mumbai' AND c.created_at >= TIMESTAMP '2025-12-02' AND random() < 0.6);
