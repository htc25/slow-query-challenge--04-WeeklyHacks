-- Checks that query.sql returns exactly what challenge/slow_report.sql returns. Both queries run
-- side by side; every row of each must appear in the other (EXCEPT ALL in both directions, so
-- duplicates and NULLs count too). Both keep the same ORDER BY, which is a total order (c.id is
-- unique), so the same rows also means the same row order.
-- Expected output: original_rows = 20, optimized_rows = 20, mismatched_rows = 0.
-- Run it after setup.sql: without the indexes each of the two queries takes about a minute.
WITH original AS (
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
                AND DATE(o.created_at) >= DATE '2026-01-01' - 90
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
                AND DATE(o.created_at) >= DATE '2026-01-01' - 90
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
        20
), optimized AS (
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
        20
)
SELECT
    (SELECT COUNT(*) FROM original) AS original_rows,
    (SELECT COUNT(*) FROM optimized) AS optimized_rows,
    (SELECT COUNT(*) FROM (
        (TABLE original EXCEPT ALL TABLE optimized)
        UNION ALL
        (TABLE optimized EXCEPT ALL TABLE original)
    ) d) AS mismatched_rows;
