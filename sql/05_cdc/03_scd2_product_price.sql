-- SESSION 2, task 2: SCD Type 2 on product price               Lead: Data Architect + ETL Engineer
-- Run AFTER source/04_price_change_may15.sql.
-- 1. Re-stages and cleans src.products (where prices were overwritten in place).
-- 2. Applies SCD Type 2 to mart.dim_product: closes old price rows at 2026-05-15 06:00:00
--    and inserts new price rows + new products (CN-0021, BK-0021).
-- 3. Runs watermark load for May 15-16 sales so they join to the new price version.
\set ON_ERROR_STOP on

-- 1. Re-stage products
DROP TABLE IF EXISTS stg.stg_products;
CREATE TABLE stg.stg_products AS
SELECT *, NULL::bigint AS batch_id, now() AS staged_at
FROM src.products;

-- 2. Re-clean products
\i sql/02_intermediate/02_clean_dimensions.sql

-- 3. Apply SCD Type 2 on mart.dim_product (Type 1 on name/category, Type 2 on unit_price)
UPDATE mart.dim_product d
SET product_name = p.product_name,
    category     = p.category
FROM int.int_products p
WHERE d.product_code = p.product_code
  AND d.is_current = true
  AND d.unit_price = p.unit_price
  AND (d.product_name IS DISTINCT FROM p.product_name OR d.category IS DISTINCT FROM p.category);

UPDATE mart.dim_product d
SET valid_to   = p.updated_at,
    is_current = false
FROM int.int_products p
WHERE d.product_code = p.product_code
  AND d.is_current = true
  AND d.unit_price <> p.unit_price
  AND p.updated_at > d.valid_from;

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

-- 4. Load May 15-16 sales via watermark CDC
\i sql/05_cdc/01_watermark_load.sql

-- Evidence 2.3: Both SCD2 versions of changed products, and sales before vs after change
SELECT product_key, product_code, product_name, unit_price, valid_from, valid_to, is_current
FROM mart.dim_product
WHERE product_code IN ('CN-0001', 'CN-0012', 'BK-0003')
ORDER BY product_code, valid_from;

SELECT
    p.product_code,
    p.product_key,
    p.unit_price AS dim_price,
    p.valid_from,
    p.valid_to,
    p.is_current,
    count(*) AS fact_rows,
    min(f.sold_at) AS earliest_sale,
    max(f.sold_at) AS latest_sale,
    sum(CASE WHEN f.txn_type = 'SALE' THEN f.line_amount ELSE -f.line_amount END) AS net_sales
FROM mart.fct_sales f
JOIN mart.dim_product p ON p.product_key = f.product_key
WHERE p.product_code IN ('CN-0001', 'CN-0012', 'BK-0003')
GROUP BY p.product_key, p.product_code, p.unit_price, p.valid_from, p.valid_to, p.is_current
ORDER BY p.product_code, p.valid_from;
