-- Every kind of write the rollup must survive. Run after setup.sql, then rollup_check.sql.
SELECT setseed(0.7);
-- new delivered / non-delivered orders, some for customers that do not exist yet
INSERT INTO orders (customer_id, status, created_at)
SELECT 1 + floor(random() * 100010)::int,
       (ARRAY['delivered','shipped','pending','cancelled'])[1 + floor(random()*4)::int],
       TIMESTAMP '2026-01-01' - make_interval(days => (random()*200)::int, mins => (random()*1440)::int)
FROM generate_series(1, 3000);
-- items for new orders, old orders, and orders that do not exist
INSERT INTO order_items (order_id, product_id, quantity, unit_price)
SELECT 1 + floor(random() * 1003100)::int, 1, 1 + floor(random()*3)::int, round((100 + random()*4900)::numeric, 2)
FROM generate_series(1, 8000);
-- single-row writes
INSERT INTO orders (customer_id, status, created_at) VALUES (126, 'delivered', '2025-12-31 23:59:59');
INSERT INTO order_items (order_id, product_id, quantity, unit_price) VALUES (currval('orders_id_seq'), 7, 2, 999.99);
-- status flips both ways
UPDATE orders SET status = CASE WHEN status = 'delivered' THEN 'cancelled' ELSE 'delivered' END
WHERE id % 997 = 0;
-- move orders across the day boundary of the report window
UPDATE orders SET created_at = TIMESTAMP '2025-10-02 23:59:59' WHERE id % 1999 = 1;
UPDATE orders SET created_at = TIMESTAMP '2025-10-03 00:00:00' WHERE id % 1999 = 2;
-- re-assign orders to other customers (incl. Mumbai ones)
UPDATE orders SET customer_id = (SELECT id FROM customers WHERE city='Mumbai' ORDER BY created_at DESC LIMIT 1)
WHERE id % 1499 = 3;
-- change the order primary key itself
UPDATE orders SET id = id + 5000000 WHERE id % 4999 = 4;
-- item edits: price, quantity, moving items between orders
UPDATE order_items SET quantity = quantity + 1, unit_price = unit_price + 0.01 WHERE id % 701 = 0;
UPDATE order_items SET order_id = order_id + 1 WHERE id % 1301 = 5;
-- deletes
DELETE FROM order_items WHERE id % 883 = 0;
DELETE FROM orders WHERE id % 2003 = 0;
-- delete every item of some delivered orders (customer keeps orders, revenue -> NULL case)
DELETE FROM order_items WHERE order_id IN (SELECT id FROM orders WHERE status='delivered' AND id % 3001 = 7);
-- customers: insert the missing ones, move city, change created_at, delete some
INSERT INTO customers (id, name, email, city, created_at)
SELECT g, 'Late ' || g, 'late' || g || '@x', 'Mumbai', TIMESTAMP '2025-12-20'
FROM generate_series(100001, 100010) g;
UPDATE customers SET city = 'Mumbai', created_at = TIMESTAMP '2025-12-15' WHERE id % 211 = 0;
UPDATE customers SET city = 'Delhi' WHERE id % 307 = 0 AND city = 'Mumbai';
UPDATE customers SET id = id + 900000 WHERE id % 4001 = 9;
DELETE FROM customers WHERE id % 5003 = 0;
-- rolled-back work must leave no trace
BEGIN; DELETE FROM order_items WHERE order_id < 5000; UPDATE orders SET status='delivered'; ROLLBACK;
