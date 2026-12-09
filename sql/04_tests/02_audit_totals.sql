-- SESSION 1, task 4: Audit totals                              Lead: Data Steward
-- Prove that nothing was lost or made up between the source and the warehouse:
--   rows:   source rows = loaded rows + rejected rows + duplicate rows removed
--   pesos:  explain every peso of difference between source line_total and warehouse line_amount
-- Works in Session 1 AND after every CDC / SCD2 / backfill load in Session 2.
\set ON_ERROR_STOP on

DO $$
DECLARE
    v_has_changelog boolean;
    v_has_reextract boolean;
    v_cl_applied    boolean := false;
    v_re_applied    boolean := false;
    v_cl_sql        text;
    v_re_sql        text;
BEGIN
    SELECT to_regclass('src.sales_change_log') IS NOT NULL INTO v_has_changelog;
    SELECT to_regclass('src.sales_reextract_20260317') IS NOT NULL INTO v_has_reextract;

    IF v_has_changelog THEN
        SELECT EXISTS (SELECT 1 FROM audit.watermarks WHERE source_name = 'src.sales_change_log' AND last_lsn IS NOT NULL)
        INTO v_cl_applied;
    END IF;

    IF v_has_reextract THEN
        SELECT EXISTS (SELECT 1 FROM audit.load_log WHERE step_name = '05_backfill_20260317' AND status = 'SUCCESS')
        INTO v_re_applied;
    END IF;

    IF v_cl_applied THEN
        v_cl_sql := $q$
            WITH cl_dedup AS (
                SELECT DISTINCT ON (lsn::bigint)
                    lsn::bigint AS lsn,
                    upper(trim(op)) AS op,
                    trim(receipt_no) AS receipt_no,
                    trim(line_no)::integer AS line_no,
                    CASE WHEN NULLIF(trim(line_total), '') IS NOT NULL
                         THEN regexp_replace(regexp_replace(trim(line_total), '^PHP\s*', '', 'i'), ',', '', 'g')::numeric(12,2)
                         ELSE 0.00::numeric(12,2)
                    END AS line_total_num
                FROM src.sales_change_log
                WHERE lsn::bigint <= COALESCE((SELECT last_lsn FROM audit.watermarks WHERE source_name = 'src.sales_change_log'), 0)
                ORDER BY lsn::bigint, ctid DESC
            ),
            -- Final state per (receipt_no, line_no) touched by the change log
            cl_final AS (
                SELECT DISTINCT ON (receipt_no, line_no)
                    receipt_no, line_no, op, line_total_num
                FROM cl_dedup
                ORDER BY receipt_no, line_no, lsn DESC
            ),
            src_keys AS (
                SELECT DISTINCT receipt_no, line_no, line_amount FROM int.int_sales
            )
            SELECT
                count(*) FILTER (WHERE cf.op IN ('I', 'U') AND sk.receipt_no IS NULL)::integer AS cl_new_rows,
                count(*) FILTER (WHERE cf.op = 'D' AND sk.receipt_no IS NOT NULL)::integer AS cl_deleted_from_src_rows,
                COALESCE(sum(
                    CASE
                        WHEN cf.op IN ('I', 'U') AND sk.receipt_no IS NULL THEN cf.line_total_num
                        WHEN cf.op IN ('I', 'U') AND sk.receipt_no IS NOT NULL THEN cf.line_total_num - sk.line_amount
                        WHEN cf.op = 'D' AND sk.receipt_no IS NOT NULL THEN -sk.line_amount
                        ELSE 0.00
                    END
                ), 0.00)::numeric(14,2) AS cl_net_pesos
            FROM cl_final cf
            LEFT JOIN src_keys sk ON sk.receipt_no = cf.receipt_no AND sk.line_no = cf.line_no
        $q$;
    ELSE
        v_cl_sql := 'SELECT 0::integer AS cl_new_rows, 0::integer AS cl_deleted_from_src_rows, 0.00::numeric(14,2) AS cl_net_pesos';
    END IF;

    IF v_re_applied THEN
        v_re_sql := $q$
            WITH re_clean AS (
                SELECT DISTINCT ON (trim(receipt_no), trim(line_no)::integer)
                    trim(receipt_no) AS receipt_no,
                    trim(line_no)::integer AS line_no,
                    regexp_replace(regexp_replace(trim(line_total), '^PHP\s*', '', 'i'), ',', '', 'g')::numeric(12,2) AS line_total_num
                FROM src.sales_reextract_20260317
                ORDER BY trim(receipt_no), trim(line_no)::integer, trim(updated_at)::timestamp DESC
            ),
            src_keys AS (
                SELECT DISTINCT receipt_no, line_no FROM int.int_sales
            )
            SELECT
                count(*) FILTER (WHERE sk.receipt_no IS NULL)::integer AS re_new_rows,
                COALESCE(sum(rc.line_total_num) FILTER (WHERE sk.receipt_no IS NULL), 0.00)::numeric(14,2) AS re_new_pesos
            FROM re_clean rc
            LEFT JOIN src_keys sk ON sk.receipt_no = rc.receipt_no AND sk.line_no = rc.line_no
        $q$;
    ELSE
        v_re_sql := 'SELECT 0::integer AS re_new_rows, 0.00::numeric(14,2) AS re_new_pesos';
    END IF;

    EXECUTE format($view$
        CREATE OR REPLACE VIEW audit.v_audit_totals AS
        WITH src_raw AS (
            SELECT
                count(*)::integer AS source_raw_rows,
                COALESCE(sum(
                    CASE
                        WHEN regexp_replace(regexp_replace(trim(line_total), '^PHP\s*', '', 'i'), ',', '', 'g') ~ '^-?\d+(\.\d+)?$'
                        THEN regexp_replace(regexp_replace(trim(line_total), '^PHP\s*', '', 'i'), ',', '', 'g')::numeric(14,2)
                        ELSE 0.00
                    END
                ), 0.00)::numeric(14,2) AS source_raw_pesos
            FROM src.sales
        ),
        rej_src AS (
            SELECT
                count(*)::integer AS rejected_rows,
                COALESCE(sum(
                    CASE
                        WHEN regexp_replace(regexp_replace(trim(line_total), '^PHP\s*', '', 'i'), ',', '', 'g') ~ '^-?\d+(\.\d+)?$'
                        THEN regexp_replace(regexp_replace(trim(line_total), '^PHP\s*', '', 'i'), ',', '', 'g')::numeric(14,2)
                        ELSE 0.00
                    END
                ), 0.00)::numeric(14,2) AS rejected_pesos
            FROM rej.rej_sales
        ),
        dedup_src AS (
            SELECT
                count(*)::integer AS duplicate_rows_removed,
                COALESCE(sum(line_amount), 0.00)::numeric(14,2) AS duplicate_pesos_removed
            FROM int.int_sales_dedup_removed
        ),
        cl AS (%s),
        re AS (%s),
        wh AS (
            SELECT
                count(*)::integer AS fct_sales_rows,
                COALESCE(sum(line_amount), 0.00)::numeric(14,2) AS fct_gross_pesos,
                COALESCE(sum(line_amount) FILTER (WHERE txn_type = 'SALE'), 0.00)::numeric(14,2) AS fct_sale_pesos,
                COALESCE(sum(line_amount) FILTER (WHERE txn_type = 'REFUND'), 0.00)::numeric(14,2) AS fct_refund_pesos,
                COALESCE(sum(CASE WHEN txn_type = 'SALE' THEN line_amount ELSE -line_amount END), 0.00)::numeric(14,2) AS fct_net_sales_pesos
            FROM mart.fct_sales
        )
        SELECT
            sr.source_raw_rows,
            cl.cl_new_rows,
            re.re_new_rows,
            ds.duplicate_rows_removed,
            rj.rejected_rows,
            cl.cl_deleted_from_src_rows,
            (sr.source_raw_rows + cl.cl_new_rows + re.re_new_rows - ds.duplicate_rows_removed - rj.rejected_rows - cl.cl_deleted_from_src_rows) AS expected_fct_rows,
            wh.fct_sales_rows,
            (wh.fct_sales_rows - (sr.source_raw_rows + cl.cl_new_rows + re.re_new_rows - ds.duplicate_rows_removed - rj.rejected_rows - cl.cl_deleted_from_src_rows)) AS row_diff,
            sr.source_raw_pesos,
            rj.rejected_pesos,
            ds.duplicate_pesos_removed,
            cl.cl_net_pesos,
            re.re_new_pesos,
            (sr.source_raw_pesos - rj.rejected_pesos - ds.duplicate_pesos_removed + cl.cl_net_pesos + re.re_new_pesos) AS expected_fct_gross_pesos,
            wh.fct_gross_pesos,
            (wh.fct_gross_pesos - (sr.source_raw_pesos - rj.rejected_pesos - ds.duplicate_pesos_removed + cl.cl_net_pesos + re.re_new_pesos)) AS peso_diff,
            wh.fct_sale_pesos,
            wh.fct_refund_pesos,
            wh.fct_net_sales_pesos
        FROM src_raw sr
        CROSS JOIN rej_src rj
        CROSS JOIN dedup_src ds
        CROSS JOIN cl
        CROSS JOIN re
        CROSS JOIN wh;
    $view$, v_cl_sql, v_re_sql);
END $$;

-- Run the single audit totals query (Evidence 1.5)
SELECT * FROM audit.v_audit_totals;
