SELECT c.id, c.name, c.city,
       COALESCE(x.delivered_orders, 0) AS delivered_orders,
       COALESCE(x.revenue, 0) AS revenue
FROM customers c
CROSS JOIN LATERAL (
    SELECT count(*) AS delivered_orders, sum(r.order_rev) AS revenue
    FROM orders o
    LEFT JOIN LATERAL (
        SELECT sum(oi.quantity * oi.unit_price) AS order_rev
        FROM order_items oi WHERE oi.order_id = o.id
    ) r ON true
    WHERE o.customer_id = c.id
      AND o.status = 'delivered'
      AND o.created_at >= DATE '2026-01-01' - 90
) x
WHERE c.city = 'Mumbai'
  AND c.created_at >= TIMESTAMP '2026-01-01' - INTERVAL '30 days'
ORDER BY x.revenue DESC NULLS LAST, c.id
LIMIT 20;
