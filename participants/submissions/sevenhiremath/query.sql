SELECT
    c.id,
    c.name,
    c.city,
    s.delivered_orders,
    s.revenue
FROM
    customers c
    CROSS JOIN LATERAL (
        SELECT
            COUNT(DISTINCT o.id) AS delivered_orders,
            SUM(oi.quantity * oi.unit_price) AS revenue
        FROM
            orders o
            LEFT JOIN order_items oi ON oi.order_id = o.id
        WHERE
            o.customer_id = c.id
            AND o.status = 'delivered'
            AND o.created_at >= (DATE '2026-01-01' - 90)::timestamp
    ) s
WHERE
    c.city = 'Mumbai'
    AND c.created_at >= TIMESTAMP '2026-01-01' - INTERVAL '30 days'
ORDER BY
    s.revenue DESC NULLS LAST,
    c.id
LIMIT
    20;
