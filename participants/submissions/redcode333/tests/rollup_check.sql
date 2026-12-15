-- Rebuilds delivered_daily from scratch and compares it with the trigger-
-- maintained one. Prints 0 when the rollup is exactly right.
-- (Rows that dropped to zero are ignored: they add 0 to every sum.)
WITH truth AS (
    SELECT o.customer_id, o.created_at::date AS day, c.city, c.created_at AS customer_created_at,
           count(*)::int AS orders, coalesce(sum(i.n), 0)::int AS items, coalesce(sum(i.rev), 0) AS revenue
    FROM orders o
    LEFT JOIN customers c ON c.id = o.customer_id
    LEFT JOIN (SELECT order_id, count(*) n, sum(quantity * unit_price) rev
               FROM order_items GROUP BY order_id) i ON i.order_id = o.id
    WHERE o.status = 'delivered'
    GROUP BY 1, 2, 3, 4
), live AS (
    SELECT customer_id, day, city, customer_created_at, orders, items, revenue
    FROM delivered_daily
    WHERE NOT (orders = 0 AND items = 0 AND revenue = 0)
)
SELECT count(*) AS mismatched_rows FROM (
    (SELECT * FROM truth EXCEPT ALL SELECT * FROM live)
    UNION ALL
    (SELECT * FROM live EXCEPT ALL SELECT * FROM truth)
) x;
