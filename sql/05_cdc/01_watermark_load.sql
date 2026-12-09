-- SESSION 2, task 1a: CDC with a watermark                     Lead: ETL Engineer
-- Picks up ONLY rows from src.sales where updated_at > audit.watermarks('mart.fct_sales').
-- Cleans, validates, deduplicates, upserts into mart.fct_sales (tracking inserts vs updates),
-- syncs stg/int/rej so audit.v_audit_totals reconciles, and advances the watermark.
-- Supports both pre- and post-POS upgrade (order_channel column in src.sales).
\set ON_ERROR_STOP on

DROP TABLE IF EXISTS pg_temp._wm_stats;
CREATE TEMP TABLE _wm_stats (
    watermark_before timestamp,
    watermark_after  timestamp,
    rows_picked_up   integer,
    rows_rejected    integer,
    rows_deduped     integer,
    rows_inserted    integer,
    rows_updated     integer
);

DO $$
DECLARE
    v_wm_before       timestamp;
    v_wm_after        timestamp;
    v_has_src_channel boolean;
    v_has_stg_channel boolean;
    v_has_fct_channel boolean;
    v_channel_expr    text;
    v_picked_up       integer := 0;
    v_rejected        integer := 0;
    v_deduped         integer := 0;
    v_inserted        integer := 0;
    v_updated         integer := 0;
BEGIN
    SELECT watermark_ts INTO v_wm_before
    FROM audit.watermarks
    WHERE source_name = 'mart.fct_sales';

    SELECT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'src' AND table_name = 'sales' AND column_name = 'order_channel'
    ) INTO v_has_src_channel;

    SELECT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'stg' AND table_name = 'stg_sales' AND column_name = 'order_channel'
    ) INTO v_has_stg_channel;

    -- Keep stg.stg_sales schema aligned if src.sales gained order_channel
    IF v_has_src_channel AND NOT v_has_stg_channel THEN
        ALTER TABLE stg.stg_sales ADD COLUMN order_channel text;
    END IF;

    SELECT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'mart' AND table_name = 'fct_sales' AND column_name = 'order_channel'
    ) INTO v_has_fct_channel;

    v_channel_expr := CASE
        WHEN v_has_src_channel THEN 's.order_channel'
        ELSE 'NULL::text'
    END;

    -- Extract only rows newer than watermark into temp delta table
    DROP TABLE IF EXISTS pg_temp._delta_raw;
    EXECUTE format($sql$
        CREATE TEMP TABLE _delta_raw AS
        SELECT
            s.ctid AS src_ctid,
            s.receipt_no, s.line_no, s.sold_at, s.branch_code, s.product_code,
            s.customer_id, s.txn_type, s.quantity, s.unit_price, s.discount,
            s.line_total, s.payment_method, s.updated_at,
            %s AS order_channel
        FROM src.sales s
        WHERE s.updated_at::timestamp > $1
    $sql$, v_channel_expr) USING v_wm_before;

    SELECT count(*) INTO v_picked_up FROM _delta_raw;

    IF v_picked_up = 0 THEN
        INSERT INTO _wm_stats VALUES (v_wm_before, v_wm_before, 0, 0, 0, 0, 0);
        RETURN;
    END IF;

    -- Sync stg.stg_sales for picked-up keys/rows (replace existing receipt_no+line_no if updated, else insert)
    DELETE FROM stg.stg_sales st
    USING _delta_raw d
    WHERE trim(st.receipt_no) = trim(d.receipt_no)
      AND trim(st.line_no) = trim(d.line_no);

    IF v_has_src_channel THEN
        INSERT INTO stg.stg_sales (
            receipt_no, line_no, sold_at, branch_code, product_code, customer_id,
            txn_type, quantity, unit_price, discount, line_total, payment_method,
            updated_at, order_channel, staged_at
        )
        SELECT receipt_no, line_no, sold_at, branch_code, product_code, customer_id,
               txn_type, quantity, unit_price, discount, line_total, payment_method,
               updated_at, order_channel, now()
        FROM _delta_raw;
    ELSE
        INSERT INTO stg.stg_sales (
            receipt_no, line_no, sold_at, branch_code, product_code, customer_id,
            txn_type, quantity, unit_price, discount, line_total, payment_method,
            updated_at, staged_at
        )
        SELECT receipt_no, line_no, sold_at, branch_code, product_code, customer_id,
               txn_type, quantity, unit_price, discount, line_total, payment_method,
               updated_at, now()
        FROM _delta_raw;
    END IF;

    -- Parse and validate delta rows
    DROP TABLE IF EXISTS pg_temp._delta_parsed;
    CREATE TEMP TABLE _delta_parsed AS
    WITH normalized AS (
        SELECT
            d.*,
            trim(d.receipt_no) AS receipt_no_clean,
            CASE WHEN trim(d.line_no) ~ '^\d+$' THEN trim(d.line_no)::integer END AS line_no_int,
            int.try_parse_timestamp(d.sold_at) AS sold_at_ts,
            upper(trim(d.branch_code)) AS branch_code_clean,
            upper(trim(d.product_code)) AS product_code_clean,
            NULLIF(upper(trim(d.customer_id)), '') AS customer_id_clean,
            upper(trim(d.txn_type)) AS txn_type_clean,
            CASE WHEN trim(d.quantity) ~ '^-?\d+$' THEN trim(d.quantity)::integer END AS quantity_int,
            CASE
                WHEN regexp_replace(regexp_replace(trim(d.unit_price), '^PHP\s*', '', 'i'), ',', '', 'g') ~ '^-?\d+(\.\d+)?$'
                THEN regexp_replace(regexp_replace(trim(d.unit_price), '^PHP\s*', '', 'i'), ',', '', 'g')::numeric(10,2)
            END AS unit_price_num,
            CASE
                WHEN NULLIF(trim(d.discount), '') IS NULL THEN 0.00::numeric(10,2)
                WHEN regexp_replace(regexp_replace(trim(d.discount), '^PHP\s*', '', 'i'), ',', '', 'g') ~ '^-?\d+(\.\d+)?$'
                THEN regexp_replace(regexp_replace(trim(d.discount), '^PHP\s*', '', 'i'), ',', '', 'g')::numeric(10,2)
            END AS discount_num,
            CASE
                WHEN regexp_replace(regexp_replace(trim(d.line_total), '^PHP\s*', '', 'i'), ',', '', 'g') ~ '^-?\d+(\.\d+)?$'
                THEN regexp_replace(regexp_replace(trim(d.line_total), '^PHP\s*', '', 'i'), ',', '', 'g')::numeric(12,2)
            END AS line_total_num,
            upper(trim(d.payment_method)) AS payment_method_clean,
            trim(d.updated_at)::timestamp AS updated_at_ts,
            NULLIF(upper(trim(d.order_channel)), '') AS order_channel_clean
        FROM _delta_raw d
    )
    SELECT
        n.*,
        CASE
            WHEN n.receipt_no_clean IS NULL OR n.receipt_no_clean = '' THEN 'missing_receipt_no'
            WHEN n.line_no_int IS NULL OR n.line_no_int <= 0 THEN 'invalid_line_no'
            WHEN NULLIF(trim(n.sold_at), '') IS NULL THEN 'missing_sold_at'
            WHEN n.sold_at_ts IS NULL THEN 'invalid_sold_at'
            WHEN n.branch_code_clean IS NULL OR n.branch_code_clean = '' THEN 'missing_branch_code'
            WHEN b.branch_code IS NULL THEN 'unknown_branch_code'
            WHEN n.product_code_clean IS NULL OR n.product_code_clean = '' THEN 'missing_product_code'
            WHEN p.product_code IS NULL THEN 'unknown_product_code'
            WHEN n.txn_type_clean NOT IN ('SALE', 'REFUND') THEN 'invalid_txn_type'
            WHEN n.quantity_int IS NULL THEN 'invalid_quantity'
            WHEN n.quantity_int <= 0 THEN 'non_positive_quantity'
            WHEN n.unit_price_num IS NULL OR n.unit_price_num <= 0 THEN 'invalid_unit_price'
            WHEN n.discount_num IS NULL OR n.discount_num < 0 THEN 'invalid_discount'
            WHEN n.line_total_num IS NULL OR n.line_total_num <= 0 THEN 'invalid_line_total'
            WHEN n.line_total_num <> (n.quantity_int * n.unit_price_num - n.discount_num) THEN 'line_total_mismatch'
            ELSE NULL
        END AS reject_reason
    FROM normalized n
    LEFT JOIN int.int_branches b ON b.branch_code = n.branch_code_clean
    LEFT JOIN int.int_products p ON p.product_code = n.product_code_clean;

    -- Log delta rejects (replace any prior reject for the same key to stay idempotent)
    DELETE FROM rej.rej_sales r
    USING _delta_parsed dp
    WHERE dp.reject_reason IS NOT NULL
      AND r.source_table IN ('stg.stg_sales', 'src.sales_delta')
      AND trim(r.receipt_no) = dp.receipt_no_clean
      AND trim(r.line_no) = trim(dp.line_no);

    INSERT INTO rej.rej_sales (
        source_table, receipt_no, line_no, sold_at, branch_code, product_code,
        customer_id, txn_type, quantity, unit_price, discount, line_total,
        payment_method, updated_at, order_channel, reject_reason
    )
    SELECT
        'src.sales_delta', receipt_no, line_no, sold_at, branch_code, product_code,
        customer_id, txn_type, quantity, unit_price, discount, line_total,
        payment_method, updated_at, order_channel_clean, reject_reason
    FROM _delta_parsed
    WHERE reject_reason IS NOT NULL;
    GET DIAGNOSTICS v_rejected = ROW_COUNT;

    -- Deduplicate valid delta rows
    DROP TABLE IF EXISTS pg_temp._delta_clean;
    CREATE TEMP TABLE _delta_clean AS
    WITH ranked AS (
        SELECT
            p.*,
            row_number() OVER (
                PARTITION BY receipt_no_clean, line_no_int
                ORDER BY updated_at_ts DESC, src_ctid DESC
            ) AS rn_key,
            row_number() OVER (
                PARTITION BY receipt_no_clean, line_no_int, sold_at_ts, branch_code_clean,
                             product_code_clean, customer_id_clean, txn_type_clean,
                             quantity_int, unit_price_num, discount_num, line_total_num,
                             payment_method_clean, updated_at_ts, order_channel_clean
                ORDER BY src_ctid DESC
            ) AS rn_exact
        FROM _delta_parsed p
        WHERE p.reject_reason IS NULL
    )
    SELECT * FROM ranked;

    -- Record duplicates removed in delta
    INSERT INTO int.int_sales_dedup_removed (
        receipt_no, line_no, txn_type, line_amount, source_updated_at, dedup_reason
    )
    SELECT
        receipt_no_clean, line_no_int, txn_type_clean, line_total_num, updated_at_ts,
        CASE WHEN rn_exact > 1 THEN 'exact_duplicate' ELSE 'superseded_conflict' END
    FROM _delta_clean
    WHERE rn_key > 1;
    GET DIAGNOSTICS v_deduped = ROW_COUNT;

    -- Sync int.int_sales with winning delta rows
    DELETE FROM int.int_sales i
    USING _delta_clean dc
    WHERE dc.rn_key = 1
      AND i.receipt_no = dc.receipt_no_clean
      AND i.line_no = dc.line_no_int;

    INSERT INTO int.int_sales (
        receipt_no, line_no, sold_at, branch_code, product_code, customer_id,
        txn_type, quantity, unit_price, discount_amount, line_amount,
        payment_method, source_updated_at, order_channel
    )
    SELECT
        receipt_no_clean, line_no_int, sold_at_ts, branch_code_clean, product_code_clean,
        customer_id_clean, txn_type_clean, quantity_int, unit_price_num, discount_num,
        line_total_num, payment_method_clean, updated_at_ts, order_channel_clean
    FROM _delta_clean
    WHERE rn_key = 1;

    -- Upsert into mart.fct_sales and capture insert vs update counts via (xmax = 0)
    DROP TABLE IF EXISTS pg_temp._upsert_counts;
    IF v_has_fct_channel THEN
        CREATE TEMP TABLE _upsert_counts AS
        WITH upserted AS (
            INSERT INTO mart.fct_sales (
                receipt_no, line_no, date_key, term_key, branch_key,
                product_key, customer_key, txn_type, payment_method,
                quantity, unit_price, discount_amount, line_amount,
                sold_at, source_updated_at, order_channel
            )
            SELECT
                dc.receipt_no_clean,
                dc.line_no_int,
                d.date_key,
                d.term_key,
                b.branch_key,
                p.product_key,
                COALESCE(c.customer_key, -1),
                dc.txn_type_clean,
                dc.payment_method_clean,
                dc.quantity_int,
                dc.unit_price_num,
                dc.discount_num,
                dc.line_total_num,
                dc.sold_at_ts,
                dc.updated_at_ts,
                dc.order_channel_clean
            FROM _delta_clean dc
            JOIN shared.dim_date d ON d.full_date = dc.sold_at_ts::date
            JOIN mart.dim_branch b ON b.branch_code = dc.branch_code_clean
            JOIN mart.dim_product p ON p.product_code = dc.product_code_clean
                                   AND dc.sold_at_ts >= p.valid_from
                                   AND dc.sold_at_ts < p.valid_to
            LEFT JOIN mart.dim_customer c ON c.customer_id = dc.customer_id_clean
            WHERE dc.rn_key = 1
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
                order_channel     = EXCLUDED.order_channel,
                loaded_at         = now()
            RETURNING (xmax = 0) AS is_insert
        )
        SELECT
            count(*) FILTER (WHERE is_insert)     AS inserted_cnt,
            count(*) FILTER (WHERE NOT is_insert) AS updated_cnt
        FROM upserted;
    ELSE
        CREATE TEMP TABLE _upsert_counts AS
        WITH upserted AS (
            INSERT INTO mart.fct_sales (
                receipt_no, line_no, date_key, term_key, branch_key,
                product_key, customer_key, txn_type, payment_method,
                quantity, unit_price, discount_amount, line_amount,
                sold_at, source_updated_at
            )
            SELECT
                dc.receipt_no_clean,
                dc.line_no_int,
                d.date_key,
                d.term_key,
                b.branch_key,
                p.product_key,
                COALESCE(c.customer_key, -1),
                dc.txn_type_clean,
                dc.payment_method_clean,
                dc.quantity_int,
                dc.unit_price_num,
                dc.discount_num,
                dc.line_total_num,
                dc.sold_at_ts,
                dc.updated_at_ts
            FROM _delta_clean dc
            JOIN shared.dim_date d ON d.full_date = dc.sold_at_ts::date
            JOIN mart.dim_branch b ON b.branch_code = dc.branch_code_clean
            JOIN mart.dim_product p ON p.product_code = dc.product_code_clean
                                   AND dc.sold_at_ts >= p.valid_from
                                   AND dc.sold_at_ts < p.valid_to
            LEFT JOIN mart.dim_customer c ON c.customer_id = dc.customer_id_clean
            WHERE dc.rn_key = 1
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
            RETURNING (xmax = 0) AS is_insert
        )
        SELECT
            count(*) FILTER (WHERE is_insert)     AS inserted_cnt,
            count(*) FILTER (WHERE NOT is_insert) AS updated_cnt
        FROM upserted;
    END IF;

    SELECT inserted_cnt, updated_cnt INTO v_inserted, v_updated FROM _upsert_counts;

    SELECT max(updated_at::timestamp) INTO v_wm_after FROM _delta_raw;

    UPDATE audit.watermarks
    SET watermark_ts = v_wm_after,
        updated_at   = now()
    WHERE source_name = 'mart.fct_sales';

    UPDATE audit.watermarks
    SET watermark_ts = v_wm_after,
        updated_at   = now()
    WHERE source_name = 'stg.stg_sales';

    INSERT INTO audit.load_log (step_name, source_name, rows_read, rows_loaded, rows_rejected, rows_deduped, finished_at, status, notes)
    VALUES (
        '01_watermark_load',
        'src.sales',
        v_picked_up,
        v_inserted + v_updated,
        v_rejected,
        v_deduped,
        now(),
        'SUCCESS',
        format('wm_before=%s, wm_after=%s, inserted=%s, updated=%s', v_wm_before, v_wm_after, v_inserted, v_updated)
    );

    INSERT INTO _wm_stats VALUES (v_wm_before, v_wm_after, v_picked_up, v_rejected, v_deduped, v_inserted, v_updated);
END $$;

SELECT * FROM _wm_stats;
