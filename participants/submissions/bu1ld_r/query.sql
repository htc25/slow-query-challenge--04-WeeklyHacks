-- challenge/slow_report.sql with one change, made in both subqueries:
--     DATE(o.created_at) >= DATE '2026-01-01' - 90   becomes   o.created_at >= DATE '2026-01-01' - 90
-- created_at is a timestamp without time zone, so both forms keep exactly the same orders: DATE()
-- only drops the time of day, and a date compared with a timestamp counts as midnight of that day.
-- With no function wrapped around the column, the date becomes a range condition on the index from
-- setup.sql, so each customer's lookup reads only the orders inside the window.
-- Run setup.sql first; the speed-up comes from the indexes it creates.
SELECT
    c.id,
    c.name,
    c.city,
    (
        SELECT
            COUNT(*)
        FROM
            orders o
        WHERE
            o.customer_id = c.id
            AND o.status = 'delivered'
            AND o.created_at >= DATE '2026-01-01' - 90
    ) AS delivered_orders,
    (
        SELECT
            SUM(oi.quantity * oi.unit_price)
        FROM
            orders o
            JOIN order_items oi ON oi.order_id = o.id
        WHERE
            o.customer_id = c.id
            AND o.status = 'delivered'
            AND o.created_at >= DATE '2026-01-01' - 90
    ) AS revenue
FROM
    customers c
WHERE
    c.city = 'Mumbai'
    AND c.created_at >= TIMESTAMP '2026-01-01' - INTERVAL '30 days'
ORDER BY
    revenue DESC NULLS LAST,
    c.id
LIMIT
    20;
