SELECT c.id, c.name, c.city, COALESCE(agg.delivered_orders, 0) AS delivered_orders, agg.revenue
FROM customers c
CROSS JOIN LATERAL (
    SELECT COUNT(*) AS delivered_orders, SUM(oi_sum.rev) AS revenue
    FROM orders o
    CROSS JOIN LATERAL (SELECT SUM(oi.quantity * oi.unit_price) AS rev FROM order_items oi WHERE oi.order_id = o.id) oi_sum
    WHERE o.customer_id = c.id AND o.status = 'delivered' AND o.created_at >= :'odate'::timestamp
) agg
WHERE c.city = :'city' AND c.created_at >= TIMESTAMP '2026-01-01' - (:'cdays' || ' days')::interval
ORDER BY agg.revenue DESC NULLS LAST, c.id LIMIT :lim;
