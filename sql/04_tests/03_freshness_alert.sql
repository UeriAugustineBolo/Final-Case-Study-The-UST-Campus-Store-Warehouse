-- SESSION 1, task 6: Freshness test and a simple alert         Lead: Data Steward
-- Rule: every branch sells Monday to Saturday. A branch is STALE when its newest sale
-- is more than 2 days older than the load date.
-- Session 1 load date = 2026-05-01. (Override with -v load_date="'YYYY-MM-DD'" if needed.)
\set ON_ERROR_STOP on
\if :{?load_date}
\else
\set load_date '''2026-05-01'''
\endif

DROP TABLE IF EXISTS _freshness_cfg;
CREATE TEMP TABLE _freshness_cfg AS
SELECT (:load_date)::date AS load_date;

DO $$
DECLARE
    v_load_date date;
    v_stale_count integer;
    v_rec record;
BEGIN
    SELECT load_date INTO v_load_date FROM _freshness_cfg;
    SELECT count(*) INTO v_stale_count
    FROM (
        SELECT b.branch_code, max(f.sold_at)::date AS newest_sale_date
        FROM mart.dim_branch b
        LEFT JOIN mart.fct_sales f ON f.branch_key = b.branch_key
        GROUP BY b.branch_code
        HAVING max(f.sold_at)::date IS NULL OR (v_load_date - max(f.sold_at)::date) > 2
    ) s;

    INSERT INTO audit.test_results (test_name, test_category, rows_failed, status, details)
    VALUES (
        'branch_sales_freshness_within_2_days',
        'freshness',
        v_stale_count,
        CASE WHEN v_stale_count = 0 THEN 'PASS' ELSE 'FAIL' END,
        format('Load date = %s; branches with newest sale > 2 days older = %s', v_load_date, v_stale_count)
    );

    FOR v_rec IN
        SELECT
            b.branch_code,
            b.branch_name,
            max(f.sold_at)::date AS newest_sale_date,
            (v_load_date - max(f.sold_at)::date) AS days_stale
        FROM mart.dim_branch b
        LEFT JOIN mart.fct_sales f ON f.branch_key = b.branch_key
        GROUP BY b.branch_code, b.branch_name
        HAVING max(f.sold_at)::date IS NULL OR (v_load_date - max(f.sold_at)::date) > 2
        ORDER BY b.branch_code
    LOOP
        INSERT INTO audit.alerts (alert_type, severity, branch_code, message)
        VALUES (
            'STALE_BRANCH_FEED',
            'WARNING',
            v_rec.branch_code,
            format('Branch %s (%s) is STALE as of %s: newest sale was %s (%s days old, threshold is 2 days).',
                   v_rec.branch_code, v_rec.branch_name, v_load_date, v_rec.newest_sale_date, v_rec.days_stale)
        );
        RAISE WARNING 'ALERT [STALE_BRANCH_FEED]: Branch % (%) is STALE as of % — newest sale: % (% days old, threshold > 2 days)',
            v_rec.branch_code, v_rec.branch_name, v_load_date, v_rec.newest_sale_date, v_rec.days_stale;
    END LOOP;
END $$;

-- Show freshness check per branch and raised alerts (Evidence 1.9)
SELECT
    b.branch_code,
    b.branch_name,
    max(f.sold_at)::date AS newest_sale_date,
    (:load_date)::date AS load_date,
    ((:load_date)::date - max(f.sold_at)::date) AS days_old,
    CASE WHEN ((:load_date)::date - max(f.sold_at)::date) > 2 THEN 'STALE' ELSE 'OK' END AS freshness_status
FROM mart.dim_branch b
LEFT JOIN mart.fct_sales f ON f.branch_key = b.branch_key
GROUP BY b.branch_code, b.branch_name
ORDER BY b.branch_code;

SELECT alert_id, raised_at, alert_type, severity, branch_code, message
FROM audit.alerts
ORDER BY alert_id DESC
LIMIT 5;
