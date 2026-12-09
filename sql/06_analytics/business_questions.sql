-- SESSION 2, task 6: Analytical SQL                            Lead: Query Analyst
-- Answers Q1 to Q6 from docs/01_business_questions.md using mart.v_net_sales.
-- Every ROLLUP / CUBE query includes a check that subtotals add up to the grand total.
\set ON_ERROR_STOP on

-- ============================================================================
-- Q1: Net sales per branch type, per branch, and per term (ROLLUP + subtotal check)
-- ============================================================================
\echo '=== Q1: Net sales by branch_type, branch, and term (ROLLUP) ==='
WITH q1 AS (
    SELECT
        b.branch_type,
        b.branch_name,
        t.term_code,
        GROUPING(b.branch_type) AS g_type,
        GROUPING(b.branch_name) AS g_branch,
        GROUPING(t.term_code)   AS g_term,
        sum(v.net_sales)        AS net_sales
    FROM mart.v_net_sales v
    JOIN mart.dim_branch b ON b.branch_key = v.branch_key
    JOIN shared.dim_term t ON t.term_key = v.term_key
    GROUP BY ROLLUP (b.branch_type, b.branch_name, t.term_code)
)
SELECT
    CASE
        WHEN g_type = 1 THEN 'GRAND TOTAL'
        WHEN g_branch = 1 THEN 'SUBTOTAL: ' || branch_type
        WHEN g_term = 1 THEN 'SUBTOTAL: ' || branch_name
        ELSE 'DETAIL'
    END AS row_level,
    COALESCE(branch_type, 'ALL') AS branch_type,
    COALESCE(branch_name, 'ALL') AS branch_name,
    COALESCE(term_code, 'ALL')   AS term_code,
    net_sales
FROM q1
ORDER BY g_type, branch_type, g_branch, branch_name, g_term, term_code;

\echo '=== Q1 Subtotal Check ==='
WITH q1 AS (
    SELECT
        b.branch_type,
        b.branch_name,
        t.term_code,
        GROUPING(b.branch_type) AS g_type,
        GROUPING(b.branch_name) AS g_branch,
        GROUPING(t.term_code)   AS g_term,
        sum(v.net_sales)        AS net_sales
    FROM mart.v_net_sales v
    JOIN mart.dim_branch b ON b.branch_key = v.branch_key
    JOIN shared.dim_term t ON t.term_key = v.term_key
    GROUP BY ROLLUP (b.branch_type, b.branch_name, t.term_code)
)
SELECT
    sum(net_sales) FILTER (WHERE g_type = 0 AND g_branch = 0 AND g_term = 0) AS sum_detail_rows,
    sum(net_sales) FILTER (WHERE g_type = 0 AND g_branch = 0 AND g_term = 1) AS sum_branch_subtotals,
    sum(net_sales) FILTER (WHERE g_type = 0 AND g_branch = 1 AND g_term = 1) AS sum_branch_type_subtotals,
    max(net_sales) FILTER (WHERE g_type = 1 AND g_branch = 1 AND g_term = 1) AS grand_total
FROM q1;

-- ============================================================================
-- Q2: Net sales across product category and customer type (CUBE + GROUPING() + check)
-- ============================================================================
\echo '=== Q2: Net sales by product category and customer type (CUBE) ==='
WITH q2 AS (
    SELECT
        p.category,
        c.customer_type,
        GROUPING(p.category)      AS g_cat,
        GROUPING(c.customer_type) AS g_cust,
        count(*)                  AS line_count,
        sum(v.net_sales)          AS net_sales
    FROM mart.v_net_sales v
    JOIN mart.dim_product p  ON p.product_key = v.product_key
    JOIN mart.dim_customer c ON c.customer_key = v.customer_key
    GROUP BY CUBE (p.category, c.customer_type)
)
SELECT
    CASE
        WHEN g_cat = 1 AND g_cust = 1 THEN 'GRAND TOTAL'
        WHEN g_cat = 1                THEN 'SUBTOTAL BY CUSTOMER_TYPE'
        WHEN g_cust = 1               THEN 'SUBTOTAL BY CATEGORY'
        ELSE 'DETAIL'
    END AS row_level,
    COALESCE(category, 'ALL CATEGORIES')           AS category,
    COALESCE(customer_type, 'ALL CUSTOMER TYPES')  AS customer_type,
    line_count,
    net_sales
FROM q2
ORDER BY g_cat, category, g_cust, customer_type;

\echo '=== Q2 Subtotal Check ==='
WITH q2 AS (
    SELECT
        GROUPING(p.category)      AS g_cat,
        GROUPING(c.customer_type) AS g_cust,
        sum(v.net_sales)          AS net_sales
    FROM mart.v_net_sales v
    JOIN mart.dim_product p  ON p.product_key = v.product_key
    JOIN mart.dim_customer c ON c.customer_key = v.customer_key
    GROUP BY CUBE (p.category, c.customer_type)
)
SELECT
    sum(net_sales) FILTER (WHERE g_cat = 0 AND g_cust = 0) AS sum_detail_cells,
    sum(net_sales) FILTER (WHERE g_cat = 0 AND g_cust = 1) AS sum_category_subtotals,
    sum(net_sales) FILTER (WHERE g_cat = 1 AND g_cust = 0) AS sum_customer_type_subtotals,
    max(net_sales) FILTER (WHERE g_cat = 1 AND g_cust = 1) AS grand_total
FROM q2;

-- ============================================================================
-- Q3: Top 5 products of each branch in each term, by net sales
-- ============================================================================
\echo '=== Q3: Top 5 products per branch per term ==='
WITH prod_sales AS (
    SELECT
        b.branch_code,
        b.branch_name,
        t.term_code,
        p.product_code,
        p.product_name,
        sum(v.signed_quantity) AS net_units,
        sum(v.net_sales)       AS net_sales
    FROM mart.v_net_sales v
    JOIN mart.dim_branch b  ON b.branch_key = v.branch_key
    JOIN shared.dim_term t  ON t.term_key = v.term_key
    JOIN mart.dim_product p ON p.product_key = v.product_key
    GROUP BY b.branch_code, b.branch_name, t.term_code, p.product_code, p.product_name
),
ranked AS (
    SELECT
        *,
        dense_rank() OVER (
            PARTITION BY branch_code, term_code
            ORDER BY net_sales DESC
        ) AS sales_rank
    FROM prod_sales
)
SELECT branch_code, term_code, sales_rank, product_code, product_name, net_units, net_sales
FROM ranked
WHERE sales_rank <= 5
ORDER BY branch_code, term_code, sales_rank, product_code;

-- ============================================================================
-- Q4a: Branch monthly net sales, MoM change (LAG), and running total within term
-- ============================================================================
\echo '=== Q4a: Branch monthly net sales, MoM change, and term running total ==='
WITH monthly AS (
    SELECT
        b.branch_code,
        t.term_code,
        d.year_month,
        sum(v.net_sales) AS monthly_net_sales
    FROM mart.v_net_sales v
    JOIN mart.dim_branch b ON b.branch_key = v.branch_key
    JOIN shared.dim_date d ON d.date_key = v.date_key
    JOIN shared.dim_term t ON t.term_key = v.term_key
    GROUP BY b.branch_code, t.term_code, d.year_month
)
SELECT
    branch_code,
    term_code,
    year_month,
    monthly_net_sales,
    monthly_net_sales - LAG(monthly_net_sales) OVER (
        PARTITION BY branch_code ORDER BY year_month
    ) AS mom_change,
    sum(monthly_net_sales) OVER (
        PARTITION BY branch_code, term_code
        ORDER BY year_month
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    ) AS term_running_total
FROM monthly
ORDER BY branch_code, year_month;

-- ============================================================================
-- Q4b: Canteens 7-day moving average of daily net sales
-- ============================================================================
\echo '=== Q4b: Canteens 7-day moving average of daily net sales (last 14 days shown) ==='
WITH canteen_daily AS (
    SELECT
        b.branch_code,
        d.full_date,
        sum(v.net_sales) AS daily_net_sales
    FROM mart.v_net_sales v
    JOIN mart.dim_branch b ON b.branch_key = v.branch_key
    JOIN shared.dim_date d ON d.date_key = v.date_key
    WHERE b.branch_type = 'CANTEEN'
    GROUP BY b.branch_code, d.full_date
),
moving AS (
    SELECT
        branch_code,
        full_date,
        daily_net_sales,
        round(AVG(daily_net_sales) OVER (
            PARTITION BY branch_code
            ORDER BY full_date
            RANGE BETWEEN INTERVAL '6 days' PRECEDING AND CURRENT ROW
        ), 2) AS moving_avg_7d
    FROM canteen_daily
)
SELECT branch_code, full_date, daily_net_sales, moving_avg_7d
FROM moving
WHERE full_date >= DATE '2026-05-05'
ORDER BY branch_code, full_date;

-- ============================================================================
-- Q5a: Do canteen sales rise in exam weeks? (dim_date.is_exam_week)
-- ============================================================================
\echo '=== Q5a: Canteen average daily net sales — exam weeks vs non-exam weeks ==='
WITH daily_canteen AS (
    SELECT
        d.full_date,
        d.is_exam_week,
        sum(v.net_sales) AS canteen_daily_net_sales
    FROM mart.v_net_sales v
    JOIN mart.dim_branch b ON b.branch_key = v.branch_key
    JOIN shared.dim_date d ON d.date_key = v.date_key
    WHERE b.branch_type = 'CANTEEN'
    GROUP BY d.full_date, d.is_exam_week
)
SELECT
    is_exam_week,
    count(*) AS active_sale_days,
    sum(canteen_daily_net_sales) AS total_net_sales,
    round(avg(canteen_daily_net_sales), 2) AS avg_daily_net_sales
FROM daily_canteen
GROUP BY is_exam_week
ORDER BY is_exam_week DESC;

-- ============================================================================
-- Q5b: Which colleges' students spend the most per buyer?
-- ============================================================================
\echo '=== Q5b: Student spending per buyer by college ==='
SELECT
    co.college_code,
    co.college_name,
    count(DISTINCT c.customer_key) AS distinct_student_buyers,
    count(*)                       AS total_lines,
    sum(v.net_sales)               AS total_net_sales,
    round(sum(v.net_sales) / count(DISTINCT c.customer_key), 2) AS net_sales_per_buyer
FROM mart.v_net_sales v
JOIN mart.dim_customer c  ON c.customer_key = v.customer_key
JOIN shared.dim_student s ON s.student_id = c.student_id AND s.is_current = true
JOIN shared.dim_program p ON p.program_key = s.program_key
JOIN shared.dim_college co ON co.college_key = p.college_key
GROUP BY co.college_code, co.college_name
ORDER BY net_sales_per_buyer DESC;

-- ============================================================================
-- Q6: After price change of May 15, 2026 — units & net sales at old vs new price
-- ============================================================================
\echo '=== Q6: Price-changed products — old price vs new price performance ==='
WITH changed_products AS (
    SELECT product_code
    FROM mart.dim_product
    GROUP BY product_code
    HAVING count(*) > 1
)
SELECT
    p.product_code,
    p.product_name,
    p.unit_price AS price_tier,
    p.valid_from,
    p.valid_to,
    CASE WHEN p.is_current THEN 'NEW PRICE' ELSE 'OLD PRICE' END AS price_period,
    count(*)               AS fact_lines,
    sum(v.signed_quantity) AS net_units_sold,
    sum(v.net_sales)       AS net_sales
FROM mart.v_net_sales v
JOIN mart.dim_product p ON p.product_key = v.product_key
JOIN changed_products cp ON cp.product_code = p.product_code
GROUP BY p.product_code, p.product_name, p.unit_price, p.valid_from, p.valid_to, p.is_current
ORDER BY p.product_code, p.valid_from;

-- ============================================================================
-- Performance Tuner (Evidence 2.12): Summary materialized view for Q3
-- ============================================================================
\echo '=== Performance Tuner: Q3 EXPLAIN (ANALYZE, BUFFERS) BEFORE summary table ==='
DROP MATERIALIZED VIEW IF EXISTS mart.mv_branch_term_product_sales;

EXPLAIN (ANALYZE, BUFFERS)
WITH prod_sales AS (
    SELECT b.branch_code, t.term_code, p.product_code, p.product_name,
           sum(v.signed_quantity) AS net_units, sum(v.net_sales) AS net_sales
    FROM mart.v_net_sales v
    JOIN mart.dim_branch b ON b.branch_key = v.branch_key
    JOIN shared.dim_term t ON t.term_key = v.term_key
    JOIN mart.dim_product p ON p.product_key = v.product_key
    GROUP BY b.branch_code, t.term_code, p.product_code, p.product_name
),
ranked AS (
    SELECT *, dense_rank() OVER (PARTITION BY branch_code, term_code ORDER BY net_sales DESC) AS sales_rank
    FROM prod_sales
)
SELECT branch_code, term_code, sales_rank, product_code, product_name, net_units, net_sales
FROM ranked WHERE sales_rank <= 5
ORDER BY branch_code, term_code, sales_rank, product_code;

CREATE MATERIALIZED VIEW mart.mv_branch_term_product_sales AS
SELECT
    b.branch_code,
    t.term_code,
    p.product_code,
    p.product_name,
    sum(v.signed_quantity) AS net_units,
    sum(v.net_sales)       AS net_sales
FROM mart.v_net_sales v
JOIN mart.dim_branch b  ON b.branch_key = v.branch_key
JOIN shared.dim_term t  ON t.term_key = v.term_key
JOIN mart.dim_product p ON p.product_key = v.product_key
GROUP BY b.branch_code, t.term_code, p.product_code, p.product_name;

ANALYZE mart.mv_branch_term_product_sales;

\echo '=== Performance Tuner: Q3 EXPLAIN (ANALYZE, BUFFERS) AFTER summary table ==='
EXPLAIN (ANALYZE, BUFFERS)
WITH ranked AS (
    SELECT *, dense_rank() OVER (PARTITION BY branch_code, term_code ORDER BY net_sales DESC) AS sales_rank
    FROM mart.mv_branch_term_product_sales
)
SELECT branch_code, term_code, sales_rank, product_code, product_name, net_units, net_sales
FROM ranked WHERE sales_rank <= 5
ORDER BY branch_code, term_code, sales_rank, product_code;
