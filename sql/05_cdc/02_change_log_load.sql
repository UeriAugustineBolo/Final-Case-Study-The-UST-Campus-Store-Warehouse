-- SESSION 2, task 1b: CDC with a change log                    Lead: ETL Engineer
-- Applies src.sales_change_log (May 8 to 14) to mart.fct_sales in LSN order:
--   - Deduplicates at-least-once deliveries by lsn
--   - Applies only events with lsn > audit.watermarks('src.sales_change_log').last_lsn
--   - I = insert, U = update (full new row), D = delete (removes from fct_sales + records tombstone)
--   - Saves last_lsn so re-running the same change log changes nothing.
\set ON_ERROR_STOP on

DROP TABLE IF EXISTS pg_temp._cl_stats;
CREATE TEMP TABLE _cl_stats (
    last_lsn_before     bigint,
    last_lsn_after      bigint,
    raw_events_new      integer,
    unique_events_new   integer,
    inserts_applied     integer,
    updates_applied     integer,
    deletes_applied     integer
);

DO $$
DECLARE
    v_last_lsn_before   bigint := 0;
    v_last_lsn_after    bigint := 0;
    v_raw_events        integer := 0;
    v_unique_events     integer := 0;
    v_ins               integer := 0;
    v_upd               integer := 0;
    v_del               integer := 0;
    v_rec               record;
BEGIN
    SELECT COALESCE(last_lsn, 0) INTO v_last_lsn_before
    FROM audit.watermarks
    WHERE source_name = 'src.sales_change_log';

    IF v_last_lsn_before IS NULL THEN
        v_last_lsn_before := 0;
    END IF;

    DROP TABLE IF EXISTS pg_temp._cl_events;
    CREATE TEMP TABLE _cl_events AS
    SELECT
        lsn::bigint AS lsn,
        xid::bigint AS xid,
        upper(trim(op)) AS op,
        committed_at::timestamp AS committed_at,
        trim(receipt_no) AS receipt_no,
        trim(line_no)::integer AS line_no,
        int.try_parse_timestamp(sold_at) AS sold_at,
        upper(trim(branch_code)) AS branch_code,
        upper(trim(product_code)) AS product_code,
        NULLIF(upper(trim(customer_id)), '') AS customer_id,
        upper(trim(txn_type)) AS txn_type,
        CASE WHEN NULLIF(trim(quantity), '') IS NOT NULL THEN trim(quantity)::integer END AS quantity,
        CASE WHEN NULLIF(trim(unit_price), '') IS NOT NULL
             THEN regexp_replace(regexp_replace(trim(unit_price), '^PHP\s*', '', 'i'), ',', '', 'g')::numeric(10,2)
        END AS unit_price,
        COALESCE(
            CASE WHEN NULLIF(trim(discount), '') IS NOT NULL
                 THEN regexp_replace(regexp_replace(trim(discount), '^PHP\s*', '', 'i'), ',', '', 'g')::numeric(10,2)
            END, 0.00::numeric(10,2)
        ) AS discount_amount,
        CASE WHEN NULLIF(trim(line_total), '') IS NOT NULL
             THEN regexp_replace(regexp_replace(trim(line_total), '^PHP\s*', '', 'i'), ',', '', 'g')::numeric(12,2)
        END AS line_amount,
        upper(trim(payment_method)) AS payment_method
    FROM src.sales_change_log
    WHERE lsn::bigint > v_last_lsn_before;

    SELECT count(*) INTO v_raw_events FROM _cl_events;

    IF v_raw_events = 0 THEN
        INSERT INTO _cl_stats VALUES (v_last_lsn_before, v_last_lsn_before, 0, 0, 0, 0, 0);
        RETURN;
    END IF;

    -- Deduplicate at-least-once deliveries by LSN and process strictly in LSN order
    DROP TABLE IF EXISTS pg_temp._cl_dedup;
    CREATE TEMP TABLE _cl_dedup AS
    SELECT DISTINCT ON (lsn) *
    FROM _cl_events
    ORDER BY lsn ASC, ctid ASC;

    SELECT count(*), max(lsn) INTO v_unique_events, v_last_lsn_after FROM _cl_dedup;

    FOR v_rec IN SELECT * FROM _cl_dedup ORDER BY lsn ASC LOOP
        IF v_rec.op IN ('I', 'U') THEN
            INSERT INTO mart.fct_sales (
                receipt_no, line_no, date_key, term_key, branch_key,
                product_key, customer_key, txn_type, payment_method,
                quantity, unit_price, discount_amount, line_amount,
                sold_at, source_updated_at
            )
            SELECT
                v_rec.receipt_no,
                v_rec.line_no,
                d.date_key,
                d.term_key,
                b.branch_key,
                p.product_key,
                COALESCE(c.customer_key, -1),
                v_rec.txn_type,
                v_rec.payment_method,
                v_rec.quantity,
                v_rec.unit_price,
                v_rec.discount_amount,
                v_rec.line_amount,
                v_rec.sold_at,
                v_rec.committed_at
            FROM shared.dim_date d
            JOIN mart.dim_branch b ON b.branch_code = v_rec.branch_code
            JOIN mart.dim_product p ON p.product_code = v_rec.product_code
                                   AND v_rec.sold_at >= p.valid_from
                                   AND v_rec.sold_at < p.valid_to
            LEFT JOIN mart.dim_customer c ON c.customer_id = v_rec.customer_id
            WHERE d.full_date = v_rec.sold_at::date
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
                loaded_at         = now();

            -- Clear any older tombstone if re-inserted/updated at a higher LSN
            DELETE FROM audit.deleted_sales_keys
            WHERE receipt_no = v_rec.receipt_no
              AND line_no = v_rec.line_no
              AND COALESCE(deleted_lsn, 0) < v_rec.lsn;

            IF v_rec.op = 'I' THEN
                v_ins := v_ins + 1;
            ELSE
                v_upd := v_upd + 1;
            END IF;

        ELSIF v_rec.op = 'D' THEN
            DELETE FROM mart.fct_sales
            WHERE receipt_no = v_rec.receipt_no
              AND line_no = v_rec.line_no;

            INSERT INTO audit.deleted_sales_keys (receipt_no, line_no, deleted_lsn, deleted_at)
            VALUES (v_rec.receipt_no, v_rec.line_no, v_rec.lsn, v_rec.committed_at)
            ON CONFLICT (receipt_no, line_no) DO UPDATE SET
                deleted_lsn = EXCLUDED.deleted_lsn,
                deleted_at  = EXCLUDED.deleted_at;

            v_del := v_del + 1;
        END IF;
    END LOOP;

    INSERT INTO audit.watermarks (source_name, watermark_ts, last_lsn, updated_at)
    VALUES ('src.sales_change_log', (SELECT max(committed_at) FROM _cl_dedup), v_last_lsn_after, now())
    ON CONFLICT (source_name) DO UPDATE SET
        watermark_ts = EXCLUDED.watermark_ts,
        last_lsn     = EXCLUDED.last_lsn,
        updated_at   = now();

    INSERT INTO audit.load_log (step_name, source_name, rows_read, rows_loaded, rows_rejected, rows_deduped, finished_at, status, notes)
    VALUES (
        '02_change_log_load',
        'src.sales_change_log',
        v_raw_events,
        v_ins + v_upd + v_del,
        0,
        v_raw_events - v_unique_events,
        now(),
        'SUCCESS',
        format('lsn=%s..%s, I=%s, U=%s, D=%s', v_last_lsn_before, v_last_lsn_after, v_ins, v_upd, v_del)
    );

    INSERT INTO _cl_stats VALUES (v_last_lsn_before, v_last_lsn_after, v_raw_events, v_unique_events, v_ins, v_upd, v_del);
END $$;

SELECT * FROM _cl_stats;
