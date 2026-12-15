-- Fallback that reads only the original tables (no rollup), for reviewers
-- who want a pure query rewrite. Uses the indexes from setup.sql section 1.
SELECT
    c.id,
    c.name,
    c.city,
    coalesce(a.delivered_orders, 0) AS delivered_orders,
    a.revenue
FROM customers c
CROSS JOIN LATERAL (
    SELECT count(*)      AS delivered_orders,
           sum(r.rev)    AS revenue
    FROM orders o
    CROSS JOIN LATERAL (
        SELECT sum(oi.quantity * oi.unit_price) AS rev
        FROM order_items oi
        WHERE oi.order_id = o.id
    ) r
    WHERE o.customer_id = c.id
      AND o.status = 'delivered'
      AND o.created_at >= DATE '2026-01-01' - 90   -- same rows as DATE(o.created_at) >= ..., but sargable
) a
WHERE c.city = 'Mumbai'
  AND c.created_at >= TIMESTAMP '2026-01-01' - INTERVAL '30 days'
ORDER BY
    a.revenue DESC NULLS LAST,
    c.id
LIMIT 20;
