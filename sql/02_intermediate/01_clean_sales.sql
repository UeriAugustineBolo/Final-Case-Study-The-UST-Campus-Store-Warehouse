-- SESSION 1, task 2: Cleaning rules for sales                  Lead: ETL Engineer
-- Turn stg.stg_sales into clean, typed rows in int.int_sales.
-- Valid rules from docs/04_source_data_dictionary.md:
--   FIX:
--     - trim and uppercase branch_code, product_code, customer_id, txn_type, payment_method
--     - standardize sold_at across YYYY-MM-DD, DD-Mon-YYYY, and MM/DD/YYYY formats
--     - strip PHP label and commas from unit_price, discount, line_total; default empty discount to 0
--     - deduplicate exact duplicates (keep 1) and conflicting duplicates (keep newest updated_at)
--   REJECT (to rej.rej_sales with reason):
--     - missing or invalid sold_at
--     - unknown or missing branch_code
--     - unknown or missing product_code
--     - invalid txn_type (must be SALE or REFUND)
--     - missing, non-integer, or non-positive quantity / line_no
--     - invalid unit_price, discount, or line_total
--     - line_total != quantity * unit_price - discount
\set ON_ERROR_STOP on

CREATE TABLE IF NOT EXISTS rej.rej_sales (
    rej_id          bigserial PRIMARY KEY,
    source_table    text NOT NULL,
    receipt_no      text,
    line_no         text,
    sold_at         text,
    branch_code     text,
    product_code    text,
    customer_id     text,
    txn_type        text,
    quantity        text,
    unit_price      text,
    discount        text,
    line_total      text,
    payment_method  text,
    updated_at      text,
    order_channel   text,
    reject_reason   text NOT NULL,
    rejected_at     timestamptz NOT NULL DEFAULT now()
);

CREATE OR REPLACE FUNCTION int.try_parse_timestamp(raw text)
RETURNS timestamp
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    t text := trim(raw);
BEGIN
    IF t IS NULL OR t = '' THEN
        RETURN NULL;
    END IF;
    IF t ~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$' THEN
        RETURN to_timestamp(t, 'YYYY-MM-DD HH24:MI:SS')::timestamp;
    ELSIF t ~ '^\d{2}-[A-Za-z]{3}-\d{4} \d{2}:\d{2}:\d{2}$' THEN
        RETURN to_timestamp(t, 'DD-Mon-YYYY HH24:MI:SS')::timestamp;
    ELSIF t ~ '^\d{2}/\d{2}/\d{4} \d{2}:\d{2}:\d{2}$' THEN
        RETURN to_timestamp(t, 'MM/DD/YYYY HH24:MI:SS')::timestamp;
    END IF;
    RETURN NULL;
EXCEPTION WHEN OTHERS THEN
    RETURN NULL;
END;
$$;

-- Ensure order_channel column exists on int.int_sales even before POS upgrade (file 05)
DROP TABLE IF EXISTS int.int_sales_parsed;

CREATE TABLE IF NOT EXISTS int.int_sales (
    receipt_no          text NOT NULL,
    line_no             integer NOT NULL,
    sold_at             timestamp NOT NULL,
    branch_code         text NOT NULL,
    product_code        text NOT NULL,
    customer_id         text,
    txn_type            text NOT NULL,
    quantity            integer NOT NULL,
    unit_price          numeric(10,2) NOT NULL,
    discount_amount     numeric(10,2) NOT NULL,
    line_amount         numeric(12,2) NOT NULL,
    payment_method      text,
    source_updated_at   timestamp NOT NULL,
    order_channel       text
);

CREATE TABLE IF NOT EXISTS int.int_sales_dedup_removed (
    receipt_no          text NOT NULL,
    line_no             integer NOT NULL,
    txn_type            text NOT NULL,
    line_amount         numeric(12,2) NOT NULL,
    source_updated_at   timestamp NOT NULL,
    dedup_reason        text NOT NULL
);

TRUNCATE TABLE int.int_sales;
TRUNCATE TABLE int.int_sales_dedup_removed;

DO $$
DECLARE
    v_has_order_channel boolean;
    v_channel_expr text;
BEGIN
    SELECT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'stg' AND table_name = 'stg_sales' AND column_name = 'order_channel'
    ) INTO v_has_order_channel;

    v_channel_expr := CASE
        WHEN v_has_order_channel THEN 'NULLIF(upper(trim(s.order_channel)), '''')'
        ELSE 'NULL::text'
    END;

    EXECUTE format($sql$
        CREATE TABLE int.int_sales_parsed AS
        WITH normalized AS (
            SELECT
                s.ctid AS src_ctid,
                s.receipt_no AS raw_receipt_no,
                s.line_no AS raw_line_no,
                s.sold_at AS raw_sold_at,
                s.branch_code AS raw_branch_code,
                s.product_code AS raw_product_code,
                s.customer_id AS raw_customer_id,
                s.txn_type AS raw_txn_type,
                s.quantity AS raw_quantity,
                s.unit_price AS raw_unit_price,
                s.discount AS raw_discount,
                s.line_total AS raw_line_total,
                s.payment_method AS raw_payment_method,
                s.updated_at AS raw_updated_at,
                %s AS order_channel,
                trim(s.receipt_no) AS receipt_no_clean,
                CASE WHEN trim(s.line_no) ~ '^\d+$' THEN trim(s.line_no)::integer END AS line_no_int,
                int.try_parse_timestamp(s.sold_at) AS sold_at_ts,
                upper(trim(s.branch_code)) AS branch_code_clean,
                upper(trim(s.product_code)) AS product_code_clean,
                NULLIF(upper(trim(s.customer_id)), '') AS customer_id_clean,
                upper(trim(s.txn_type)) AS txn_type_clean,
                CASE WHEN trim(s.quantity) ~ '^-?\d+$' THEN trim(s.quantity)::integer END AS quantity_int,
                CASE
                    WHEN regexp_replace(regexp_replace(trim(s.unit_price), '^PHP\s*', '', 'i'), ',', '', 'g') ~ '^-?\d+(\.\d+)?$'
                    THEN regexp_replace(regexp_replace(trim(s.unit_price), '^PHP\s*', '', 'i'), ',', '', 'g')::numeric(10,2)
                END AS unit_price_num,
                CASE
                    WHEN NULLIF(trim(s.discount), '') IS NULL THEN 0.00::numeric(10,2)
                    WHEN regexp_replace(regexp_replace(trim(s.discount), '^PHP\s*', '', 'i'), ',', '', 'g') ~ '^-?\d+(\.\d+)?$'
                    THEN regexp_replace(regexp_replace(trim(s.discount), '^PHP\s*', '', 'i'), ',', '', 'g')::numeric(10,2)
                END AS discount_num,
                CASE
                    WHEN regexp_replace(regexp_replace(trim(s.line_total), '^PHP\s*', '', 'i'), ',', '', 'g') ~ '^-?\d+(\.\d+)?$'
                    THEN regexp_replace(regexp_replace(trim(s.line_total), '^PHP\s*', '', 'i'), ',', '', 'g')::numeric(12,2)
                END AS line_total_num,
                upper(trim(s.payment_method)) AS payment_method_clean,
                trim(s.updated_at)::timestamp AS updated_at_ts
            FROM stg.stg_sales s
        ),
        validated AS (
            SELECT
                n.*,
                (b.branch_code IS NOT NULL) AS has_valid_branch,
                (p.product_code IS NOT NULL) AS has_valid_product,
                CASE
                    WHEN n.receipt_no_clean IS NULL OR n.receipt_no_clean = '' THEN 'missing_receipt_no'
                    WHEN n.line_no_int IS NULL OR n.line_no_int <= 0 THEN 'invalid_line_no'
                    WHEN NULLIF(trim(n.raw_sold_at), '') IS NULL THEN 'missing_sold_at'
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
            LEFT JOIN int.int_products p ON p.product_code = n.product_code_clean
        )
        SELECT * FROM validated;
    $sql$, v_channel_expr);
END $$;

-- Refresh rejects for stg.stg_sales (also clears incremental src.sales_delta rejects so full reruns don't double-count)
DELETE FROM rej.rej_sales WHERE source_table IN ('stg.stg_sales', 'src.sales_delta');
INSERT INTO rej.rej_sales (
    source_table, receipt_no, line_no, sold_at, branch_code, product_code,
    customer_id, txn_type, quantity, unit_price, discount, line_total,
    payment_method, updated_at, order_channel, reject_reason
)
SELECT
    'stg.stg_sales', raw_receipt_no, raw_line_no, raw_sold_at, raw_branch_code, raw_product_code,
    raw_customer_id, raw_txn_type, raw_quantity, raw_unit_price, raw_discount, raw_line_total,
    raw_payment_method, raw_updated_at, order_channel, reject_reason
FROM int.int_sales_parsed
WHERE reject_reason IS NOT NULL;

-- Deduplicate valid rows:
--   1. Exact duplicates: keep 1
--   2. Conflicting duplicates on (receipt_no_clean, line_no_int): keep newest updated_at_ts
INSERT INTO int.int_sales (
    receipt_no, line_no, sold_at, branch_code, product_code, customer_id,
    txn_type, quantity, unit_price, discount_amount, line_amount,
    payment_method, source_updated_at, order_channel
)
WITH valid_ranked AS (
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
                         payment_method_clean, updated_at_ts, order_channel
            ORDER BY src_ctid DESC
        ) AS rn_exact
    FROM int.int_sales_parsed p
    WHERE p.reject_reason IS NULL
)
SELECT
    receipt_no_clean     AS receipt_no,
    line_no_int          AS line_no,
    sold_at_ts           AS sold_at,
    branch_code_clean    AS branch_code,
    product_code_clean   AS product_code,
    customer_id_clean    AS customer_id,
    txn_type_clean       AS txn_type,
    quantity_int         AS quantity,
    unit_price_num       AS unit_price,
    discount_num         AS discount_amount,
    line_total_num       AS line_amount,
    payment_method_clean AS payment_method,
    updated_at_ts        AS source_updated_at,
    order_channel
FROM valid_ranked
WHERE rn_key = 1;

-- Keep an explicit table of duplicate rows removed for audit totals
INSERT INTO int.int_sales_dedup_removed (
    receipt_no, line_no, txn_type, line_amount, source_updated_at, dedup_reason
)
WITH valid_ranked AS (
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
                         payment_method_clean, updated_at_ts, order_channel
            ORDER BY src_ctid DESC
        ) AS rn_exact
    FROM int.int_sales_parsed p
    WHERE p.reject_reason IS NULL
)
SELECT
    receipt_no_clean AS receipt_no,
    line_no_int AS line_no,
    txn_type_clean AS txn_type,
    line_total_num AS line_amount,
    updated_at_ts AS source_updated_at,
    CASE WHEN rn_exact > 1 THEN 'exact_duplicate' ELSE 'superseded_conflict' END AS dedup_reason
FROM valid_ranked
WHERE rn_key > 1;

-- Log all sales cleaning rules (FIX, REJECT, DEDUP)
DELETE FROM audit.cleaning_rules_log WHERE target_table = 'int.int_sales';

INSERT INTO audit.cleaning_rules_log (target_table, rule_name, action_type, problem_desc, rows_touched)
SELECT 'int.int_sales', 'trim_upper_branch_code', 'FIX',
       'Trimmed spaces and uppercased branch_code',
       count(*) FILTER (WHERE raw_branch_code <> branch_code_clean AND reject_reason IS NULL)
FROM int.int_sales_parsed
UNION ALL
SELECT 'int.int_sales', 'trim_upper_product_code', 'FIX',
       'Trimmed spaces and uppercased product_code',
       count(*) FILTER (WHERE raw_product_code <> product_code_clean AND reject_reason IS NULL)
FROM int.int_sales_parsed
UNION ALL
SELECT 'int.int_sales', 'uppercase_txn_type', 'FIX',
       'Standardized txn_type to uppercase SALE / REFUND',
       count(*) FILTER (WHERE raw_txn_type <> txn_type_clean AND reject_reason IS NULL)
FROM int.int_sales_parsed
UNION ALL
SELECT 'int.int_sales', 'standardize_sold_at_dates', 'FIX',
       'Parsed DD-Mon-YYYY and MM/DD/YYYY sold_at formats to timestamp',
       count(*) FILTER (WHERE sold_at_ts IS NOT NULL AND trim(raw_sold_at) !~ '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$')
FROM int.int_sales_parsed
UNION ALL
SELECT 'int.int_sales', 'strip_currency_from_unit_price', 'FIX',
       'Removed PHP prefix and commas from unit_price',
       count(*) FILTER (WHERE raw_unit_price ~* 'PHP|,')
FROM int.int_sales_parsed
UNION ALL
SELECT 'int.int_sales', 'default_empty_discount_to_zero', 'FIX',
       'Defaulted empty discount string to 0.00',
       count(*) FILTER (WHERE NULLIF(trim(raw_discount), '') IS NULL)
FROM int.int_sales_parsed
UNION ALL
SELECT 'int.int_sales', 'remove_exact_duplicates', 'DEDUP',
       'Removed identical duplicate receipt lines',
       count(*) FILTER (WHERE dedup_reason = 'exact_duplicate')
FROM int.int_sales_dedup_removed
UNION ALL
SELECT 'int.int_sales', 'resolve_conflicting_duplicates', 'DEDUP',
       'Kept row with newest updated_at on conflicting duplicate receipt lines',
       count(*) FILTER (WHERE dedup_reason = 'superseded_conflict')
FROM int.int_sales_dedup_removed
UNION ALL
SELECT 'int.int_sales', 'reject_invalid_rows', 'REJECT',
       'Sent rows failing date, branch, product, txn_type, quantity, or line_total checks to rej.rej_sales',
       count(*) FILTER (WHERE reject_reason IS NOT NULL)
FROM int.int_sales_parsed;

-- Summary evidence 1.2
SELECT target_table, rule_name, action_type, problem_desc, rows_touched
FROM audit.cleaning_rules_log
ORDER BY rule_id;
