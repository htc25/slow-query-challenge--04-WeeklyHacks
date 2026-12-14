-- ShopRush report: top 20 recent Mumbai customers by 90-day delivered revenue.
-- Same columns, values, types, NULLs and row order as challenge/slow_report.sql.
SELECT
    c.id,
    c.name,
    c.city,
    s.delivered_orders,
    s.revenue
FROM
    customers c
    CROSS JOIN LATERAL (
        -- One pass over this customer's delivered orders in the window gives both numbers.
        SELECT
            count(*)          AS delivered_orders,  -- counts orders, not items
            sum(i.order_total) AS revenue           -- NULL when there are no items, as in the original
        FROM
            orders o
            LEFT JOIN LATERAL (
                SELECT
                    sum(oi.quantity * oi.unit_price) AS order_total
                FROM
                    order_items oi
                WHERE
                    oi.order_id = o.id
            ) i ON true
        WHERE
            o.customer_id = c.id
            AND o.status = 'delivered'
            -- DATE(o.created_at) >= d  <=>  o.created_at >= d (midnight), for every timestamp
            -- including +/-infinity; this form can use the index range.
            AND o.created_at >= DATE '2026-01-01' - 90
    ) s
WHERE
    c.city = 'Mumbai'
    AND c.created_at >= TIMESTAMP '2026-01-01' - INTERVAL '30 days'
ORDER BY
    s.revenue DESC NULLS LAST,
    c.id
LIMIT
    20;
