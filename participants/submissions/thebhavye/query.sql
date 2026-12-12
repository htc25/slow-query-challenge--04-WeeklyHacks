-- ShopRush slow report — optimized
-- Same output as challenge/slow_report.sql (columns, values, order).
--
-- Notes on equivalence:
--   * DATE(o.created_at) >= DATE '2026-01-01' - 90   (= 2025-10-03)
--     is rewritten as   o.created_at >= TIMESTAMP '2025-10-03 00:00:00'
--     which selects exactly the same rows but is index-friendly (sargable).
--   * delivered_orders = count of matching orders (0 when none), as before.
--   * revenue = SUM(quantity * unit_price) over the same orders' items;
--     summing per-order sums gives the identical NUMERIC result, and stays
--     NULL when there are no matching orders/items, so NULLS LAST ordering is unchanged.
SELECT
    c.id,
    c.name,
    c.city,
    COALESCE(agg.delivered_orders, 0) AS delivered_orders,
    agg.revenue
FROM customers c
CROSS JOIN LATERAL (
    SELECT
        COUNT(*)            AS delivered_orders,
        SUM(oi_sum.rev)     AS revenue
    FROM orders o
    CROSS JOIN LATERAL (
        SELECT SUM(oi.quantity * oi.unit_price) AS rev
        FROM order_items oi
        WHERE oi.order_id = o.id
    ) oi_sum
    WHERE o.customer_id = c.id
      AND o.status = 'delivered'
      AND o.created_at >= TIMESTAMP '2025-10-03 00:00:00'
) agg
WHERE c.city = 'Mumbai'
  AND c.created_at >= TIMESTAMP '2026-01-01' - INTERVAL '30 days'
ORDER BY
    agg.revenue DESC NULLS LAST,
    c.id
LIMIT 20;
