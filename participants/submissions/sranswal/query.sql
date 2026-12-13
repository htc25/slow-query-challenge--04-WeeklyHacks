WITH target_customers AS (
    SELECT
        id,
        name,
        city
    FROM
        customers
    WHERE
        city = 'Mumbai'
        AND created_at >= TIMESTAMP '2026-01-01' - INTERVAL '30 days'
),
order_totals AS (
    SELECT
        o.customer_id,
        COUNT(DISTINCT o.id) AS delivered_orders,
        SUM(oi.quantity * oi.unit_price) AS revenue
    FROM
        target_customers tc
        JOIN orders o
            ON o.customer_id = tc.id
            AND o.status = 'delivered'
            AND o.created_at >= TIMESTAMP '2026-01-01' - INTERVAL '90 days'
        LEFT JOIN order_items oi
            ON oi.order_id = o.id
    GROUP BY
        o.customer_id
)
SELECT
    tc.id,
    tc.name,
    tc.city,
    COALESCE(ot.delivered_orders, 0) AS delivered_orders,
    ot.revenue
FROM
    target_customers tc
    LEFT JOIN order_totals ot
        ON ot.customer_id = tc.id
ORDER BY
    ot.revenue DESC NULLS LAST,
    tc.id
LIMIT
    20;
