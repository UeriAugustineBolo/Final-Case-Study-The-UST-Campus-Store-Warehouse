-- SESSION 1, task 3: Surrogate key lookup and fact load        Lead: ETL Engineer
-- Look up date_key, term_key, branch_key, product_key (SCD2 by sold_at), customer_key,
-- and upsert into mart.fct_sales. Safe to rerun: idempotent on (receipt_no, line_no) and
-- respects tombstones in audit.deleted_sales_keys.
\set ON_ERROR_STOP on

DO $$
DECLARE
    v_has_fct_channel boolean;
    v_rows_affected integer;
BEGIN
    SELECT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'mart' AND table_name = 'fct_sales' AND column_name = 'order_channel'
    ) INTO v_has_fct_channel;

    IF v_has_fct_channel THEN
        INSERT INTO mart.fct_sales (
            receipt_no, line_no, date_key, term_key, branch_key,
            product_key, customer_key, txn_type, payment_method,
            quantity, unit_price, discount_amount, line_amount,
            sold_at, source_updated_at, order_channel
        )
        SELECT
            s.receipt_no,
            s.line_no,
            d.date_key,
            d.term_key,
            b.branch_key,
            p.product_key,
            COALESCE(c.customer_key, -1) AS customer_key,
            s.txn_type,
            s.payment_method,
            s.quantity,
            s.unit_price,
            s.discount_amount,
            s.line_amount,
            s.sold_at,
            s.source_updated_at,
            s.order_channel
        FROM int.int_sales s
        JOIN shared.dim_date d
          ON d.full_date = s.sold_at::date
        JOIN mart.dim_branch b
          ON b.branch_code = s.branch_code
        JOIN mart.dim_product p
          ON p.product_code = s.product_code
         AND s.sold_at >= p.valid_from
         AND s.sold_at < p.valid_to
        LEFT JOIN mart.dim_customer c
          ON c.customer_id = s.customer_id
        LEFT JOIN audit.deleted_sales_keys del
          ON del.receipt_no = s.receipt_no
         AND del.line_no = s.line_no
         AND s.source_updated_at <= del.deleted_at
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
            order_channel     = COALESCE(EXCLUDED.order_channel, mart.fct_sales.order_channel),
            loaded_at         = now()
        WHERE mart.fct_sales.source_updated_at < EXCLUDED.source_updated_at
           OR (mart.fct_sales.order_channel IS DISTINCT FROM EXCLUDED.order_channel AND EXCLUDED.order_channel IS NOT NULL);
    ELSE
        INSERT INTO mart.fct_sales (
            receipt_no, line_no, date_key, term_key, branch_key,
            product_key, customer_key, txn_type, payment_method,
            quantity, unit_price, discount_amount, line_amount,
            sold_at, source_updated_at
        )
        SELECT
            s.receipt_no,
            s.line_no,
            d.date_key,
            d.term_key,
            b.branch_key,
            p.product_key,
            COALESCE(c.customer_key, -1) AS customer_key,
            s.txn_type,
            s.payment_method,
            s.quantity,
            s.unit_price,
            s.discount_amount,
            s.line_amount,
            s.sold_at,
            s.source_updated_at
        FROM int.int_sales s
        JOIN shared.dim_date d
          ON d.full_date = s.sold_at::date
        JOIN mart.dim_branch b
          ON b.branch_code = s.branch_code
        JOIN mart.dim_product p
          ON p.product_code = s.product_code
         AND s.sold_at >= p.valid_from
         AND s.sold_at < p.valid_to
        LEFT JOIN mart.dim_customer c
          ON c.customer_id = s.customer_id
        LEFT JOIN audit.deleted_sales_keys del
          ON del.receipt_no = s.receipt_no
         AND del.line_no = s.line_no
         AND s.source_updated_at <= del.deleted_at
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
        WHERE mart.fct_sales.source_updated_at < EXCLUDED.source_updated_at;
    END IF;

    GET DIAGNOSTICS v_rows_affected = ROW_COUNT;

    INSERT INTO audit.load_log (step_name, source_name, rows_read, rows_loaded, rows_rejected, rows_deduped, finished_at, status)
    VALUES (
        '02_load_fct_sales',
        'int.int_sales',
        (SELECT count(*) FROM stg.stg_sales),
        v_rows_affected,
        (SELECT count(*) FROM rej.rej_sales WHERE source_table = 'stg.stg_sales'),
        (SELECT count(*) FROM int.int_sales_dedup_removed),
        now(),
        'SUCCESS'
    );
END $$;

-- ------------------------------------------------------------------ Evidence 1.4: Fact count & key integrity
SELECT count(*) AS fct_sales_rows FROM mart.fct_sales;

SELECT
    count(*) FILTER (WHERE d.date_key IS NULL)     AS missing_date_key,
    count(*) FILTER (WHERE t.term_key IS NULL)     AS missing_term_key,
    count(*) FILTER (WHERE b.branch_key IS NULL)   AS missing_branch_key,
    count(*) FILTER (WHERE p.product_key IS NULL)  AS missing_product_key,
    count(*) FILTER (WHERE c.customer_key IS NULL) AS missing_customer_key,
    count(*) FILTER (WHERE f.sold_at < p.valid_from OR f.sold_at >= p.valid_to) AS wrong_scd2_product_period
FROM mart.fct_sales f
LEFT JOIN shared.dim_date d     ON d.date_key = f.date_key
LEFT JOIN shared.dim_term t     ON t.term_key = f.term_key
LEFT JOIN mart.dim_branch b     ON b.branch_key = f.branch_key
LEFT JOIN mart.dim_product p    ON p.product_key = f.product_key
LEFT JOIN mart.dim_customer c   ON c.customer_key = f.customer_key;
