-- SESSION 2, task 3: Late and changed data                     Lead: ETL Engineer
-- Run AFTER source/05_late_sales_and_new_column_may19.sql.
--   a) Adds order_channel to mart.fct_sales (pre-upgrade rows stay valid with NULL).
--   b) Runs watermark load (picks up May 18-19 sales + 2 late May 13-14 offline sales).
--   c) Verifies late sales join to the old SCD2 price row that was true on their sold_at date.
\set ON_ERROR_STOP on

-- Evolve star schema non-destructively (recorded as ADR-003 in docs/03_ADR-001_architecture.md)
ALTER TABLE mart.fct_sales ADD COLUMN IF NOT EXISTS order_channel text;

-- Run watermark load (also evolves stg.stg_sales dynamically and loads new/late rows)
\i sql/05_cdc/01_watermark_load.sql

-- Evidence 2.5: New column in staging and mart (old rows remain valid)
SELECT
    coalesce(order_channel, '(NULL - pre-upgrade)') AS stg_order_channel,
    count(*) AS stg_rows
FROM stg.stg_sales
GROUP BY 1
ORDER BY 1;

SELECT
    coalesce(order_channel, '(NULL - pre-upgrade)') AS mart_order_channel,
    count(*) AS fct_rows,
    sum(CASE WHEN txn_type = 'SALE' THEN line_amount ELSE -line_amount END) AS net_sales
FROM mart.fct_sales
GROUP BY 1
ORDER BY 1;

-- Evidence 2.4: Late sales joined to dim_product showing old price true on sold_at
SELECT
    f.receipt_no,
    f.line_no,
    f.sold_at,
    f.source_updated_at,
    p.product_code,
    p.product_key,
    p.unit_price AS dim_price_on_sale_date,
    p.valid_from,
    p.valid_to,
    p.is_current,
    f.unit_price AS fact_unit_price,
    f.line_amount,
    f.order_channel
FROM mart.fct_sales f
JOIN mart.dim_product p ON p.product_key = f.product_key
WHERE f.receipt_no IN ('CNT-TYK-20260513-9001', 'CNT-TYK-20260514-9002')
ORDER BY f.sold_at;
