-- SESSION 1, task 3: Load the dimensions FIRST                 Lead: ETL Engineer
-- Loads shared.dim_term, shared.dim_date, mart.dim_branch, mart.dim_product (SCD Type 2),
-- and mart.dim_customer. Safe to rerun (idempotent).
\set ON_ERROR_STOP on

-- ------------------------------------------------------------------ 1. shared.dim_term
INSERT INTO shared.dim_term (term_key, term_code, academic_year, term_name, start_date, end_date)
VALUES (-1, 'NO-TERM', 'N/A', 'No Term / Outside Academic Calendar', NULL, NULL)
ON CONFLICT (term_key) DO NOTHING;

INSERT INTO shared.dim_term (term_key, term_code, academic_year, term_name, start_date, end_date)
SELECT
    replace(trim(term_code), '-', '')::integer AS term_key,
    trim(term_code)                            AS term_code,
    trim(academic_year)                        AS academic_year,
    trim(term_name)                            AS term_name,
    start_date::date                           AS start_date,
    end_date::date                             AS end_date
FROM stg.stg_academic_calendar
ON CONFLICT (term_key) DO UPDATE SET
    term_code     = EXCLUDED.term_code,
    academic_year = EXCLUDED.academic_year,
    term_name     = EXCLUDED.term_name,
    start_date    = EXCLUDED.start_date,
    end_date      = EXCLUDED.end_date;

-- ------------------------------------------------------------------ 2. shared.dim_date (2025-08-01 .. 2026-07-31)
INSERT INTO shared.dim_date (
    date_key, full_date, day_name, day_of_week, week_of_year,
    month_no, month_name, year_month, quarter_no, year_no,
    is_weekend, is_exam_week, term_key
)
SELECT
    to_char(d, 'YYYYMMDD')::integer               AS date_key,
    d                                             AS full_date,
    trim(to_char(d, 'Day'))                       AS day_name,
    extract(isodow FROM d)::smallint              AS day_of_week,
    extract(week FROM d)::smallint                AS week_of_year,
    extract(month FROM d)::smallint               AS month_no,
    trim(to_char(d, 'Month'))                     AS month_name,
    to_char(d, 'YYYY-MM')                         AS year_month,
    extract(quarter FROM d)::smallint             AS quarter_no,
    extract(year FROM d)::smallint                AS year_no,
    (extract(isodow FROM d) IN (6, 7))            AS is_weekend,
    COALESCE((
        SELECT true
        FROM stg.stg_academic_calendar c
        WHERE (NULLIF(trim(c.prelim_exam_start), '') IS NOT NULL AND d BETWEEN c.prelim_exam_start::date AND c.prelim_exam_end::date)
           OR (NULLIF(trim(c.final_exam_start), '')  IS NOT NULL AND d BETWEEN c.final_exam_start::date  AND c.final_exam_end::date)
        LIMIT 1
    ), false)                                     AS is_exam_week,
    COALESCE((
        SELECT replace(trim(c.term_code), '-', '')::integer
        FROM stg.stg_academic_calendar c
        WHERE d BETWEEN c.start_date::date AND c.end_date::date
        LIMIT 1
    ), -1)                                        AS term_key
FROM generate_series(DATE '2025-08-01', DATE '2026-07-31', INTERVAL '1 day') AS gs(d)
ON CONFLICT (date_key) DO UPDATE SET
    day_name     = EXCLUDED.day_name,
    day_of_week  = EXCLUDED.day_of_week,
    week_of_year = EXCLUDED.week_of_year,
    month_no     = EXCLUDED.month_no,
    month_name   = EXCLUDED.month_name,
    year_month   = EXCLUDED.year_month,
    quarter_no   = EXCLUDED.quarter_no,
    year_no      = EXCLUDED.year_no,
    is_weekend   = EXCLUDED.is_weekend,
    is_exam_week = EXCLUDED.is_exam_week,
    term_key     = EXCLUDED.term_key;

-- ------------------------------------------------------------------ 3. mart.dim_branch (Type 1)
INSERT INTO mart.dim_branch (branch_code, branch_name, branch_type, building)
SELECT branch_code, branch_name, branch_type, building
FROM int.int_branches
ON CONFLICT (branch_code) DO UPDATE SET
    branch_name = EXCLUDED.branch_name,
    branch_type = EXCLUDED.branch_type,
    building    = EXCLUDED.building;

-- ------------------------------------------------------------------ 4. mart.dim_product (Type 2 on unit_price, Type 1 on name/category)
-- Step 4a: Type 1 overwrite on name/category when current price is unchanged
UPDATE mart.dim_product d
SET product_name = p.product_name,
    category     = p.category
FROM int.int_products p
WHERE d.product_code = p.product_code
  AND d.is_current = true
  AND d.unit_price = p.unit_price
  AND (d.product_name IS DISTINCT FROM p.product_name OR d.category IS DISTINCT FROM p.category);

-- Step 4b: Close current row if unit_price changed and source updated_at is newer
UPDATE mart.dim_product d
SET valid_to   = p.updated_at,
    is_current = false
FROM int.int_products p
WHERE d.product_code = p.product_code
  AND d.is_current = true
  AND d.unit_price <> p.unit_price
  AND p.updated_at > d.valid_from;

-- Step 4c: Insert new version (initial products or newly changed prices)
INSERT INTO mart.dim_product (product_code, product_name, category, unit_price, valid_from, valid_to, is_current)
SELECT
    p.product_code,
    p.product_name,
    p.category,
    p.unit_price,
    p.updated_at AS valid_from,
    TIMESTAMP '9999-12-31 00:00:00' AS valid_to,
    true AS is_current
FROM int.int_products p
WHERE NOT EXISTS (
    SELECT 1 FROM mart.dim_product d
    WHERE d.product_code = p.product_code
      AND d.is_current = true
)
ON CONFLICT (product_code, valid_from) DO NOTHING;

-- ------------------------------------------------------------------ 5. mart.dim_customer (Type 1 + -1 unknown row)
INSERT INTO mart.dim_customer (customer_key, customer_id, customer_type, student_id, staff_no)
VALUES (-1, 'UNKNOWN', 'UNKNOWN', NULL, NULL)
ON CONFLICT (customer_key) DO NOTHING;

INSERT INTO mart.dim_customer (customer_id, customer_type, student_id, staff_no)
SELECT customer_id, customer_type, student_id, staff_no
FROM int.int_customers
ON CONFLICT (customer_id) DO UPDATE SET
    customer_type = EXCLUDED.customer_type,
    student_id    = EXCLUDED.student_id,
    staff_no      = EXCLUDED.staff_no;

SELECT setval(
    pg_get_serial_sequence('mart.dim_customer', 'customer_key'),
    GREATEST((SELECT max(customer_key) FROM mart.dim_customer), 1)
);

-- ------------------------------------------------------------------ Evidence 1.3: Dimension row counts & special -1 rows
SELECT 'shared.dim_term'     AS dimension_table, count(*) AS row_count FROM shared.dim_term
UNION ALL SELECT 'shared.dim_date',     count(*) FROM shared.dim_date
UNION ALL SELECT 'mart.dim_branch',     count(*) FROM mart.dim_branch
UNION ALL SELECT 'mart.dim_product',    count(*) FROM mart.dim_product
UNION ALL SELECT 'mart.dim_customer',   count(*) FROM mart.dim_customer
ORDER BY dimension_table;

SELECT * FROM shared.dim_term WHERE term_key = -1;
SELECT * FROM mart.dim_customer WHERE customer_key = -1;
