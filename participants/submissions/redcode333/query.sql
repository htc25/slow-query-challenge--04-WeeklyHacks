-- ShopRush #04 - optimized report (run setup.sql first).
-- Same columns, values and order as challenge/slow_report.sql.
--   * delivered_daily holds, per customer per day, the delivered orders,
--     their item rows and SUM(quantity * unit_price); triggers keep it exact.
--   * day = created_at::date, so "day >= DATE '2026-01-01' - 90" keeps exactly
--     the orders that DATE(o.created_at) >= DATE '2026-01-01' - 90 kept.
--   * revenue is NULL when the customer has no delivered item rows in the
--     window, exactly like SUM() over an empty join in the original.
SELECT
    c.id,
    c.name,
    c.city,
    coalesce(s.delivered_orders, 0)        AS delivered_orders,
    CASE WHEN s.items > 0 THEN s.revenue END AS revenue
FROM customers c
LEFT JOIN (
    SELECT customer_id,
           sum(orders)  AS delivered_orders,
           sum(items)   AS items,
           sum(revenue) AS revenue
    FROM delivered_daily
    WHERE city = 'Mumbai'
      AND customer_created_at >= TIMESTAMP '2026-01-01' - INTERVAL '30 days'
      AND day >= DATE '2026-01-01' - 90
    GROUP BY customer_id
) s ON s.customer_id = c.id
WHERE c.city = 'Mumbai'
  AND c.created_at >= TIMESTAMP '2026-01-01' - INTERVAL '30 days'
ORDER BY
    revenue DESC NULLS LAST,
    c.id
LIMIT 20;
