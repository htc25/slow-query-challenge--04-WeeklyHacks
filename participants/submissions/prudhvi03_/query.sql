SELECT
    c.id,
    c.name,
    c.city,
    agg.delivered_orders,
    agg.revenue
FROM
    customers c
    CROSS JOIN LATERAL (
        SELECT
            COUNT(*) AS delivered_orders,
            SUM(oi_sum.order_revenue) AS revenue
        FROM
            orders o
            CROSS JOIN LATERAL (
                SELECT
                    SUM(oi.quantity * oi.unit_price) AS order_revenue
                FROM
                    order_items oi
                WHERE
                    oi.order_id = o.id
            ) oi_sum
        WHERE
            o.customer_id = c.id
            AND o.status = 'delivered'
            AND o.created_at >= (DATE '2026-01-01' - 90)::timestamp
    ) agg
WHERE
    c.city = 'Mumbai'
    AND c.created_at >= TIMESTAMP '2026-01-01' - INTERVAL '30 days'
ORDER BY
    agg.revenue DESC NULLS LAST,
    c.id
LIMIT
    20;
