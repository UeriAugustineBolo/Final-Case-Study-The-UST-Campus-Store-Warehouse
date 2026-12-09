-- SESSION 1, task 2: Cleaning rules for products, branches, customers
-- Lead: ETL Engineer
-- Trim and fix codes, standardize types, and deduplicate so each table has one clean row per key.
\set ON_ERROR_STOP on

-- ------------------------------------------------------------------ 1. int.int_branches
DROP TABLE IF EXISTS int.int_branches;
CREATE TABLE int.int_branches AS
SELECT DISTINCT ON (upper(trim(branch_code)))
    upper(trim(branch_code)) AS branch_code,
    trim(branch_name)        AS branch_name,
    upper(trim(branch_type)) AS branch_type,
    trim(building)           AS building,
    opened_on::date          AS opened_on
FROM stg.stg_branches
ORDER BY upper(trim(branch_code)), ctid DESC;

-- ------------------------------------------------------------------ 2. int.int_products
DROP TABLE IF EXISTS int.int_products;
CREATE TABLE int.int_products AS
SELECT DISTINCT ON (upper(trim(product_code)))
    upper(trim(product_code))                                                      AS product_code,
    trim(product_name)                                                             AS product_name,
    COALESCE(NULLIF(trim(category), ''), 'Uncategorized')                          AS category,
    regexp_replace(regexp_replace(trim(unit_price), '^PHP\s*', '', 'i'), ',', '', 'g')::numeric(10,2) AS unit_price,
    upper(trim(is_active)) = 'Y'                                                   AS is_active,
    trim(updated_at)::timestamp                                                    AS updated_at
FROM stg.stg_products
ORDER BY upper(trim(product_code)), trim(updated_at)::timestamp DESC, ctid ASC;

-- ------------------------------------------------------------------ 3. int.int_customers
DROP TABLE IF EXISTS int.int_customers;
CREATE TABLE int.int_customers AS
SELECT DISTINCT ON (upper(trim(customer_id)))
    upper(trim(customer_id))   AS customer_id,
    upper(trim(customer_type)) AS customer_type,
    CASE
        WHEN upper(trim(customer_type)) = 'STUDENT' THEN upper(trim(id_number))
        ELSE NULL
    END                        AS student_id,
    CASE
        WHEN upper(trim(customer_type)) = 'STAFF' THEN upper(trim(id_number))
        ELSE NULL
    END                        AS staff_no,
    trim(full_name)            AS full_name,
    registered_on::date        AS registered_on
FROM stg.stg_customers
ORDER BY upper(trim(customer_id)), registered_on::date DESC, ctid ASC;

-- ------------------------------------------------------------------ Log cleaning rules for dimensions
DELETE FROM audit.cleaning_rules_log WHERE target_table IN ('int.int_products', 'int.int_customers');

INSERT INTO audit.cleaning_rules_log (target_table, rule_name, action_type, problem_desc, rows_touched)
SELECT 'int.int_products', 'trim_and_upper_product_code', 'FIX',
       'Trimmed whitespace and uppercased product_code (e.g. " BK-0019", "cn-0007")',
       count(*) FILTER (WHERE product_code <> upper(trim(product_code)))
FROM stg.stg_products
UNION ALL
SELECT 'int.int_products', 'default_empty_category', 'FIX',
       'Replaced empty category with "Uncategorized"',
       count(*) FILTER (WHERE NULLIF(trim(category), '') IS NULL)
FROM stg.stg_products
UNION ALL
SELECT 'int.int_products', 'strip_currency_from_unit_price', 'FIX',
       'Removed PHP prefix and thousands commas from unit_price',
       count(*) FILTER (WHERE unit_price ~* 'PHP|,')
FROM stg.stg_products
UNION ALL
SELECT 'int.int_products', 'dedup_product_code', 'DEDUP',
       'Removed duplicate product_code rows after case normalization (cn-0007)',
       (SELECT count(*) FROM stg.stg_products) - (SELECT count(*) FROM int.int_products)
UNION ALL
SELECT 'int.int_customers', 'uppercase_customer_type', 'FIX',
       'Standardized customer_type to uppercase STUDENT / STAFF',
       count(*) FILTER (WHERE customer_type <> upper(trim(customer_type)))
FROM stg.stg_customers
UNION ALL
SELECT 'int.int_customers', 'clean_customer_id_number', 'FIX',
       'Trimmed and uppercased student/staff id_number',
       count(*) FILTER (WHERE id_number <> upper(trim(id_number)))
FROM stg.stg_customers
UNION ALL
SELECT 'int.int_customers', 'dedup_customer_id', 'DEDUP',
       'Removed duplicate customer_id rows (C0021)',
       (SELECT count(*) FROM stg.stg_customers) - (SELECT count(*) FROM int.int_customers);

SELECT target_table, rule_name, action_type, rows_touched
FROM audit.cleaning_rules_log
WHERE target_table IN ('int.int_products', 'int.int_customers')
ORDER BY rule_id;
