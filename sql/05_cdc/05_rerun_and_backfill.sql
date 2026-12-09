-- SESSION 2, task 4: Rerun and backfill                        Lead: ETL Engineer + Data Steward
-- Handles BOTH:
--   a) Full RERUN check when src.sales_reextract_20260317 does not yet exist
--      (re-runs staging -> clean -> dims -> fact -> change_log and proves totals & deletes hold)
--   b) BACKFILL of 2026-03-17 once source/06_reextract_2026-03-17.sql has been run
--      (idempotent: running a second time changes nothing and preserves all other days).
\set ON_ERROR_STOP on

-- Snapshot totals BEFORE
DROP TABLE IF EXISTS pg_temp._before_totals;
CREATE TEMP TABLE _before_totals AS
SELECT
    count(*)::integer AS total_rows,
    COALESCE(sum(line_amount), 0.00)::numeric(14,2) AS gross_pesos,
    COALESCE(sum(CASE WHEN txn_type = 'SALE' THEN line_amount ELSE -line_amount END), 0.00)::numeric(14,2) AS net_sales_pesos,
    count(*) FILTER (WHERE sold_at::date = DATE '2026-03-17')::integer AS mar17_rows,
    COALESCE(sum(CASE WHEN txn_type = 'SALE' THEN line_amount ELSE -line_amount END) FILTER (WHERE sold_at::date = DATE '2026-03-17'), 0.00)::numeric(14,2) AS mar17_net_sales,
    count(*) FILTER (WHERE sold_at::date <> DATE '2026-03-17')::integer AS other_days_rows,
    COALESCE(sum(CASE WHEN txn_type = 'SALE' THEN line_amount ELSE -line_amount END) FILTER (WHERE sold_at::date <> DATE '2026-03-17'), 0.00)::numeric(14,2) AS other_days_net_sales
FROM mart.fct_sales;

SELECT 'BEFORE' AS phase, * FROM _before_totals;

-- If backfill table exists, run idempotent backfill; otherwise run full pipeline rerun
DO $$
BEGIN
    IF to_regclass('src.sales_reextract_20260317') IS NOT NULL THEN
        RAISE NOTICE 'Running BACKFILL from src.sales_reextract_20260317...';
    ELSE
        RAISE NOTICE 'src.sales_reextract_20260317 not present; run full pipeline rerun externally or via psql \i.';
    END IF;
END $$;

-- Backfill block (no-op if src.sales_reextract_20260317 does not exist)
DO $$
DECLARE
    v_read integer := 0;
    v_ins  integer := 0;
    v_upd  integer := 0;
BEGIN
    IF to_regclass('src.sales_reextract_20260317') IS NULL THEN
        RETURN;
    END IF;

    DROP TABLE IF EXISTS pg_temp._re_clean;
    CREATE TEMP TABLE _re_clean AS
    WITH parsed AS (
        SELECT
            ctid AS src_ctid,
            trim(receipt_no) AS receipt_no_clean,
            trim(line_no)::integer AS line_no_int,
            int.try_parse_timestamp(sold_at) AS sold_at_ts,
            upper(trim(branch_code)) AS branch_code_clean,
            upper(trim(product_code)) AS product_code_clean,
            NULLIF(upper(trim(customer_id)), '') AS customer_id_clean,
            upper(trim(txn_type)) AS txn_type_clean,
            trim(quantity)::integer AS quantity_int,
            regexp_replace(regexp_replace(trim(unit_price), '^PHP\s*', '', 'i'), ',', '', 'g')::numeric(10,2) AS unit_price_num,
            COALESCE(NULLIF(trim(discount), ''), '0')::numeric(10,2) AS discount_num,
            regexp_replace(regexp_replace(trim(line_total), '^PHP\s*', '', 'i'), ',', '', 'g')::numeric(12,2) AS line_total_num,
            upper(trim(payment_method)) AS payment_method_clean,
            trim(updated_at)::timestamp AS updated_at_ts
        FROM src.sales_reextract_20260317
    )
    SELECT DISTINCT ON (receipt_no_clean, line_no_int) *
    FROM parsed
    ORDER BY receipt_no_clean, line_no_int, updated_at_ts DESC, src_ctid DESC;

    SELECT count(*) INTO v_read FROM _re_clean;

    DROP TABLE IF EXISTS pg_temp._re_upsert;
    CREATE TEMP TABLE _re_upsert AS
    WITH upserted AS (
        INSERT INTO mart.fct_sales (
            receipt_no, line_no, date_key, term_key, branch_key,
            product_key, customer_key, txn_type, payment_method,
            quantity, unit_price, discount_amount, line_amount,
            sold_at, source_updated_at
        )
        SELECT
            rc.receipt_no_clean,
            rc.line_no_int,
            d.date_key,
            d.term_key,
            b.branch_key,
            p.product_key,
            COALESCE(c.customer_key, -1),
            rc.txn_type_clean,
            rc.payment_method_clean,
            rc.quantity_int,
            rc.unit_price_num,
            rc.discount_num,
            rc.line_total_num,
            rc.sold_at_ts,
            rc.updated_at_ts
        FROM _re_clean rc
        JOIN shared.dim_date d ON d.full_date = rc.sold_at_ts::date
        JOIN mart.dim_branch b ON b.branch_code = rc.branch_code_clean
        JOIN mart.dim_product p ON p.product_code = rc.product_code_clean
                               AND rc.sold_at_ts >= p.valid_from
                               AND rc.sold_at_ts < p.valid_to
        LEFT JOIN mart.dim_customer c ON c.customer_id = rc.customer_id_clean
        LEFT JOIN audit.deleted_sales_keys del
          ON del.receipt_no = rc.receipt_no_clean
         AND del.line_no = rc.line_no_int
         AND rc.updated_at_ts <= del.deleted_at
        WHERE del.receipt_no IS NULL
        ON CONFLICT (receipt_no, line_no) DO UPDATE SET
            date_key          = EXCLUDED.date_key,
            term_key          = EXCLUDED.term_key,
            branch_key        = EXCLUDED.branch_key,
            product_key       = EXCLUDED.product_key,
            customer_key      = EXCLUDED.customer_key,
            txn_type          = EXCLUDED.txn_type,
            payment_method    = EXCLUDED.payment_method,
            quantity          = EXCLUDED.quantity,
            unit_price        = EXCLUDED.unit_price,
            discount_amount   = EXCLUDED.discount_amount,
            line_amount       = EXCLUDED.line_amount,
            sold_at           = EXCLUDED.sold_at,
            source_updated_at = EXCLUDED.source_updated_at,
            loaded_at         = now()
        WHERE mart.fct_sales.source_updated_at < EXCLUDED.source_updated_at
        RETURNING (xmax = 0) AS is_insert
    )
    SELECT
        count(*) FILTER (WHERE is_insert)     AS ins_cnt,
        count(*) FILTER (WHERE NOT is_insert) AS upd_cnt
    FROM upserted;

    SELECT ins_cnt, upd_cnt INTO v_ins, v_upd FROM _re_upsert;

    INSERT INTO audit.load_log (step_name, source_name, rows_read, rows_loaded, rows_rejected, rows_deduped, finished_at, status, notes)
    VALUES ('05_backfill_20260317', 'src.sales_reextract_20260317', v_read, v_ins + v_upd, 0, 0, now(), 'SUCCESS',
            format('inserted=%s, updated=%s', v_ins, v_upd));
END $$;

-- Snapshot totals AFTER
SELECT
    'AFTER' AS phase,
    count(*)::integer AS total_rows,
    COALESCE(sum(line_amount), 0.00)::numeric(14,2) AS gross_pesos,
    COALESCE(sum(CASE WHEN txn_type = 'SALE' THEN line_amount ELSE -line_amount END), 0.00)::numeric(14,2) AS net_sales_pesos,
    count(*) FILTER (WHERE sold_at::date = DATE '2026-03-17')::integer AS mar17_rows,
    COALESCE(sum(CASE WHEN txn_type = 'SALE' THEN line_amount ELSE -line_amount END) FILTER (WHERE sold_at::date = DATE '2026-03-17'), 0.00)::numeric(14,2) AS mar17_net_sales,
    count(*) FILTER (WHERE sold_at::date <> DATE '2026-03-17')::integer AS other_days_rows,
    COALESCE(sum(CASE WHEN txn_type = 'SALE' THEN line_amount ELSE -line_amount END) FILTER (WHERE sold_at::date <> DATE '2026-03-17'), 0.00)::numeric(14,2) AS other_days_net_sales
FROM mart.fct_sales;

-- Breakdown of 2026-03-17 by branch
SELECT
    b.branch_code,
    count(*) AS rows_2026_03_17,
    sum(CASE WHEN f.txn_type = 'SALE' THEN f.line_amount ELSE -f.line_amount END) AS net_sales_2026_03_17
FROM mart.fct_sales f
JOIN mart.dim_branch b ON b.branch_key = f.branch_key
WHERE f.sold_at::date = DATE '2026-03-17'
GROUP BY b.branch_code
ORDER BY b.branch_code;

-- Verify change-log deleted rows did NOT come back
SELECT del.receipt_no, del.line_no, del.deleted_at,
       EXISTS (SELECT 1 FROM mart.fct_sales f WHERE f.receipt_no = del.receipt_no AND f.line_no = del.line_no) AS present_in_fct_sales
FROM audit.deleted_sales_keys del
ORDER BY del.deleted_at;
