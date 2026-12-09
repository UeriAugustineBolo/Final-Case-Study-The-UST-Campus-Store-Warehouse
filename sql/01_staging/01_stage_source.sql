-- SESSION 1, task 1: Staging                                   Lead: ETL Engineer
-- Copy every src table into a stg_ table WITHOUT changing it (same columns, all text).
-- Add only load metadata (batch_id, staged_at) and initialize audit tables + starting watermark.
-- Handles schema evolution (order_channel added in Session 2 file 05) cleanly.
--
-- Evidence: row counts of src.* next to stg.* (they must be equal).
\set ON_ERROR_STOP on

-- ------------------------------------------------------------------ Audit metadata tables
CREATE TABLE IF NOT EXISTS audit.load_log (
    batch_id        bigserial PRIMARY KEY,
    step_name       text NOT NULL,
    source_name     text NOT NULL,
    rows_read       integer NOT NULL DEFAULT 0,
    rows_loaded     integer NOT NULL DEFAULT 0,
    rows_rejected   integer NOT NULL DEFAULT 0,
    rows_deduped    integer NOT NULL DEFAULT 0,
    started_at      timestamptz NOT NULL DEFAULT now(),
    finished_at     timestamptz,
    status          text NOT NULL DEFAULT 'SUCCESS',
    notes           text
);

CREATE TABLE IF NOT EXISTS audit.watermarks (
    source_name     text PRIMARY KEY,
    watermark_ts    timestamp,
    last_lsn        bigint,
    updated_at      timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS audit.cleaning_rules_log (
    rule_id         serial PRIMARY KEY,
    recorded_at     timestamptz NOT NULL DEFAULT now(),
    target_table    text NOT NULL,
    rule_name       text NOT NULL,
    action_type     text NOT NULL CHECK (action_type IN ('FIX', 'REJECT', 'DEDUP')),
    problem_desc    text NOT NULL,
    rows_touched    integer NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS audit.test_results (
    test_id         bigserial PRIMARY KEY,
    run_at          timestamptz NOT NULL DEFAULT now(),
    test_name       text NOT NULL,
    test_category   text NOT NULL CHECK (test_category IN ('completeness', 'validity', 'uniqueness', 'consistency', 'freshness')),
    rows_failed     integer NOT NULL,
    status          text NOT NULL CHECK (status IN ('PASS', 'FAIL')),
    details         text
);

CREATE TABLE IF NOT EXISTS audit.alerts (
    alert_id        bigserial PRIMARY KEY,
    raised_at       timestamptz NOT NULL DEFAULT now(),
    alert_type      text NOT NULL,
    severity        text NOT NULL,
    branch_code     text,
    message         text NOT NULL,
    resolved        boolean NOT NULL DEFAULT false
);

CREATE TABLE IF NOT EXISTS audit.deleted_sales_keys (
    receipt_no      text NOT NULL,
    line_no         integer NOT NULL,
    deleted_lsn     bigint,
    deleted_at      timestamp NOT NULL,
    PRIMARY KEY (receipt_no, line_no)
);

-- ------------------------------------------------------------------ Staging tables (all text, unchanged)
DO $$
DECLARE
    v_batch_id bigint;
    v_has_order_channel boolean;
    v_sales_count integer;
BEGIN
    INSERT INTO audit.load_log (step_name, source_name, status, notes)
    VALUES ('01_stage_source', 'src.*', 'RUNNING', 'Full copy of src tables into stg schema')
    RETURNING batch_id INTO v_batch_id;

    -- 1. stg_branches
    DROP TABLE IF EXISTS stg.stg_branches;
    CREATE TABLE stg.stg_branches AS
    SELECT *, v_batch_id AS batch_id, now() AS staged_at FROM src.branches;

    -- 2. stg_products
    DROP TABLE IF EXISTS stg.stg_products;
    CREATE TABLE stg.stg_products AS
    SELECT *, v_batch_id AS batch_id, now() AS staged_at FROM src.products;

    -- 3. stg_customers
    DROP TABLE IF EXISTS stg.stg_customers;
    CREATE TABLE stg.stg_customers AS
    SELECT *, v_batch_id AS batch_id, now() AS staged_at FROM src.customers;

    -- 4. stg_academic_calendar
    DROP TABLE IF EXISTS stg.stg_academic_calendar;
    CREATE TABLE stg.stg_academic_calendar AS
    SELECT *, v_batch_id AS batch_id, now() AS staged_at FROM src.academic_calendar;

    -- 5. stg_sales (supports pre- and post-POS upgrade with order_channel)
    SELECT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'src' AND table_name = 'sales' AND column_name = 'order_channel'
    ) INTO v_has_order_channel;

    DROP TABLE IF EXISTS stg.stg_sales;
    IF v_has_order_channel THEN
        CREATE TABLE stg.stg_sales AS
        SELECT receipt_no, line_no, sold_at, branch_code, product_code, customer_id,
               txn_type, quantity, unit_price, discount, line_total, payment_method,
               updated_at, order_channel, v_batch_id AS batch_id, now() AS staged_at
        FROM src.sales;
    ELSE
        CREATE TABLE stg.stg_sales AS
        SELECT receipt_no, line_no, sold_at, branch_code, product_code, customer_id,
               txn_type, quantity, unit_price, discount, line_total, payment_method,
               updated_at, v_batch_id AS batch_id, now() AS staged_at
        FROM src.sales;
    END IF;

    -- 6. stg_enroll_students
    DROP TABLE IF EXISTS stg.stg_enroll_students;
    CREATE TABLE stg.stg_enroll_students AS
    SELECT *, v_batch_id AS batch_id, now() AS staged_at FROM src.enroll_students;

    -- 7. stg_enroll_courses
    DROP TABLE IF EXISTS stg.stg_enroll_courses;
    CREATE TABLE stg.stg_enroll_courses AS
    SELECT *, v_batch_id AS batch_id, now() AS staged_at FROM src.enroll_courses;

    -- 8. stg_enroll_enrollments
    DROP TABLE IF EXISTS stg.stg_enroll_enrollments;
    CREATE TABLE stg.stg_enroll_enrollments AS
    SELECT *, v_batch_id AS batch_id, now() AS staged_at FROM src.enroll_enrollments;

    -- Save starting watermark for staging if not already set (or initialize on first run)
    INSERT INTO audit.watermarks (source_name, watermark_ts, updated_at)
    SELECT 'stg.stg_sales', max(updated_at::timestamp), now()
    FROM stg.stg_sales
    ON CONFLICT (source_name) DO UPDATE
        SET watermark_ts = EXCLUDED.watermark_ts,
            updated_at   = now();

    -- Initialize mart.fct_sales watermark only if not yet recorded (so CDC watermarks are preserved on rerun)
    INSERT INTO audit.watermarks (source_name, watermark_ts, updated_at)
    SELECT 'mart.fct_sales', max(updated_at::timestamp), now()
    FROM stg.stg_sales
    ON CONFLICT (source_name) DO NOTHING;

    SELECT count(*) INTO v_sales_count FROM stg.stg_sales;

    UPDATE audit.load_log
    SET rows_read = v_sales_count,
        rows_loaded = v_sales_count,
        finished_at = now(),
        status = 'SUCCESS'
    WHERE batch_id = v_batch_id;
END $$;

-- ------------------------------------------------------------------ Evidence 1.1: Row counts src vs stg
SELECT 'branches'            AS table_name, (SELECT count(*) FROM src.branches) AS src_rows, (SELECT count(*) FROM stg.stg_branches) AS stg_rows
UNION ALL SELECT 'products',           (SELECT count(*) FROM src.products),           (SELECT count(*) FROM stg.stg_products)
UNION ALL SELECT 'customers',          (SELECT count(*) FROM src.customers),          (SELECT count(*) FROM stg.stg_customers)
UNION ALL SELECT 'academic_calendar',  (SELECT count(*) FROM src.academic_calendar),  (SELECT count(*) FROM stg.stg_academic_calendar)
UNION ALL SELECT 'sales',              (SELECT count(*) FROM src.sales),              (SELECT count(*) FROM stg.stg_sales)
UNION ALL SELECT 'enroll_students',    (SELECT count(*) FROM src.enroll_students),    (SELECT count(*) FROM stg.stg_enroll_students)
UNION ALL SELECT 'enroll_courses',     (SELECT count(*) FROM src.enroll_courses),     (SELECT count(*) FROM stg.stg_enroll_courses)
UNION ALL SELECT 'enroll_enrollments', (SELECT count(*) FROM src.enroll_enrollments), (SELECT count(*) FROM stg.stg_enroll_enrollments)
ORDER BY table_name;

SELECT source_name, watermark_ts FROM audit.watermarks ORDER BY source_name;
