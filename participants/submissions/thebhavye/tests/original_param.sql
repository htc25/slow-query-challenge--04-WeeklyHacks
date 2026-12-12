SELECT c.id, c.name, c.city,
 (SELECT COUNT(*) FROM orders o WHERE o.customer_id = c.id AND o.status = 'delivered' AND DATE(o.created_at) >= :'odate'::date) AS delivered_orders,
 (SELECT SUM(oi.quantity * oi.unit_price) FROM orders o JOIN order_items oi ON oi.order_id = o.id
   WHERE o.customer_id = c.id AND o.status = 'delivered' AND DATE(o.created_at) >= :'odate'::date) AS revenue
FROM customers c
WHERE c.city = :'city' AND c.created_at >= TIMESTAMP '2026-01-01' - (:'cdays' || ' days')::interval
ORDER BY revenue DESC NULLS LAST, c.id LIMIT :lim;
