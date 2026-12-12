\set city Mumbai
\set cdays 30
\set odate 2025-10-03
\set lim ALL
BEGIN;
INSERT INTO customers (id,name,email,city,created_at) VALUES
 (900001,'Edge A','a@x','Mumbai','2025-12-30'),
 (900002,'Edge B','b@x','Mumbai','2025-12-30'),
 (900003,'Edge C','c@x','Mumbai','2025-12-30'),
 (900004,'Tie 1','t1@x','Mumbai','2025-12-30'),
 (900005,'Tie 2','t2@x','Mumbai','2025-12-30');
INSERT INTO orders (id,customer_id,status,created_at) VALUES
 (9000001,900001,'delivered','2025-10-03 00:00:00'),        -- exactly on boundary: included
 (9000002,900001,'delivered','2025-10-02 23:59:59.999999'), -- 1 microsecond before: excluded
 (9000003,900001,'shipped',  '2025-12-01'),                 -- wrong status: excluded
 (9000004,900001,'delivered','2025-12-01'),                 -- delivered, no items: counted, adds no revenue
 (9000005,900002,'delivered','2025-12-01'),                 -- B: only an item-less order -> count 1, revenue NULL
 (9000006,900004,'delivered','2025-12-01'),
 (9000007,900005,'delivered','2025-12-01');
INSERT INTO order_items (order_id,product_id,quantity,unit_price) VALUES
 (9000001,1,2,1000.50),(9000001,2,1,0.01),(9000002,1,3,999.99),(9000003,1,1,5000),
 (9000006,1,1,77777.77),(9000007,1,1,77777.77),            -- exact revenue tie -> id breaks tie
 (9000005,1,1,1.00);
UPDATE order_items SET quantity = 3 WHERE order_id = 9000001 AND product_id = 1;   -- update
DELETE FROM order_items WHERE order_id = 9000005;                                  -- B back to no items
UPDATE order_items SET order_id = 9000004 WHERE order_id = 9000001 AND product_id = 2; -- move item across orders
\o edge_original.txt
\i tests/original_param.sql
\o edge_optimized.txt
\i tests/query_param.sql
\o
ROLLBACK;
