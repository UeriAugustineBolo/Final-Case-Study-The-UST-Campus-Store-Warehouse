-- SESSION 2, task 7: One governed metric                       Lead: Query Analyst
-- Single source of truth for "net sales":
--   net_sales = line_amount for SALE lines, minus line_amount for REFUND lines.
--   - line_amount is already net of discount (quantity * unit_price - discount_amount)
--   - voided/deleted and rejected rows are excluded from mart.fct_sales
--   - security_invoker = true ensures PostgreSQL Row-Level Security (Session 3) is enforced
\set ON_ERROR_STOP on

CREATE OR REPLACE VIEW mart.v_net_sales
WITH (security_invoker = true) AS
SELECT
    f.sales_key,
    f.receipt_no,
    f.line_no,
    f.date_key,
    f.term_key,
    f.branch_key,
    f.product_key,
    f.customer_key,
    f.txn_type,
    f.payment_method,
    f.quantity,
    f.unit_price,
    f.discount_amount,
    f.line_amount,
    f.sold_at,
    CASE WHEN f.txn_type = 'SALE' THEN f.quantity    ELSE -f.quantity    END AS signed_quantity,
    CASE WHEN f.txn_type = 'SALE' THEN f.line_amount ELSE 0.00::numeric(12,2) END AS gross_sale_amount,
    CASE WHEN f.txn_type = 'REFUND' THEN f.line_amount ELSE 0.00::numeric(12,2) END AS refund_amount,
    CASE WHEN f.txn_type = 'SALE' THEN f.line_amount ELSE -f.line_amount END AS net_sales
FROM mart.fct_sales f;

-- Evidence 2.10: Two independent queries reading the single governed metric and agreeing on the total
-- Query A: Overall total by transaction type
SELECT
    count(*) AS total_lines,
    sum(gross_sale_amount) AS total_gross_sales,
    sum(refund_amount)     AS total_refunds,
    sum(net_sales)         AS total_net_sales
FROM mart.v_net_sales;

-- Query B: Net sales broken down by branch (sum of branches equals Query A total)
SELECT
    COALESCE(b.branch_name, 'ALL BRANCHES (GRAND TOTAL)') AS branch_name,
    count(*) AS lines,
    sum(v.net_sales) AS net_sales
FROM mart.v_net_sales v
JOIN mart.dim_branch b ON b.branch_key = v.branch_key
GROUP BY ROLLUP (b.branch_name)
ORDER BY b.branch_name NULLS LAST;
