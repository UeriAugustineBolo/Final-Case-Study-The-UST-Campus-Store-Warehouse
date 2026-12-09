-- SESSION 1, task 6: Data-quality tests                        Lead: Data Steward
-- Runs completeness, validity, uniqueness, and consistency tests and logs results
-- into audit.test_results. Raises WARNING if any test fails.
\set ON_ERROR_STOP on

DO $$
DECLARE
    v_failed integer;
BEGIN
    -- 1. COMPLETENESS: required columns in mart.fct_sales must not be NULL
    SELECT count(*) INTO v_failed
    FROM mart.fct_sales
    WHERE receipt_no IS NULL OR line_no IS NULL OR date_key IS NULL OR term_key IS NULL
       OR branch_key IS NULL OR product_key IS NULL OR customer_key IS NULL
       OR txn_type IS NULL OR quantity IS NULL OR unit_price IS NULL
       OR discount_amount IS NULL OR line_amount IS NULL OR sold_at IS NULL;
    INSERT INTO audit.test_results (test_name, test_category, rows_failed, status, details)
    VALUES ('fct_sales_required_fields_not_null', 'completeness', v_failed,
            CASE WHEN v_failed = 0 THEN 'PASS' ELSE 'FAIL' END,
            'Checks no NULL keys, amounts, quantities, or timestamps in mart.fct_sales');

    -- 2. COMPLETENESS: dim_product must have non-empty product_name and category
    SELECT count(*) INTO v_failed
    FROM mart.dim_product
    WHERE NULLIF(trim(product_name), '') IS NULL OR NULLIF(trim(category), '') IS NULL;
    INSERT INTO audit.test_results (test_name, test_category, rows_failed, status, details)
    VALUES ('dim_product_name_and_category_present', 'completeness', v_failed,
            CASE WHEN v_failed = 0 THEN 'PASS' ELSE 'FAIL' END,
            'Checks every product version has a non-empty name and category (Uncategorized fallback applied)');

    -- 3. VALIDITY: positive quantities, prices, non-negative discounts, valid txn_type
    SELECT count(*) INTO v_failed
    FROM mart.fct_sales
    WHERE quantity <= 0 OR unit_price <= 0 OR discount_amount < 0 OR line_amount <= 0
       OR txn_type NOT IN ('SALE', 'REFUND');
    INSERT INTO audit.test_results (test_name, test_category, rows_failed, status, details)
    VALUES ('fct_sales_valid_ranges_and_txn_type', 'validity', v_failed,
            CASE WHEN v_failed = 0 THEN 'PASS' ELSE 'FAIL' END,
            'Checks quantity>0, unit_price>0, discount>=0, line_amount>0, txn_type in (SALE, REFUND)');

    -- 4. VALIDITY: shared.dim_student follows class standard S + 7 digits and 5 colleges
    SELECT (
        (SELECT count(*) FROM shared.dim_student WHERE student_id !~ '^S\d{7}$')
      + (SELECT CASE WHEN count(*) = 5 AND count(*) FILTER (WHERE college_code IN ('CCS','CoE','CBA','CAL','CoS')) = 5 THEN 0 ELSE 1 END FROM shared.dim_college)
    ) INTO v_failed;
    INSERT INTO audit.test_results (test_name, test_category, rows_failed, status, details)
    VALUES ('shared_dims_class_standards', 'validity', v_failed,
            CASE WHEN v_failed = 0 THEN 'PASS' ELSE 'FAIL' END,
            'Checks student_id format S+7 digits and exactly 5 standard colleges');

    -- 5. UNIQUENESS: grain (receipt_no, line_no) is unique in mart.fct_sales
    SELECT count(*) INTO v_failed
    FROM (
        SELECT receipt_no, line_no
        FROM mart.fct_sales
        GROUP BY receipt_no, line_no
        HAVING count(*) > 1
    ) d;
    INSERT INTO audit.test_results (test_name, test_category, rows_failed, status, details)
    VALUES ('fct_sales_unique_receipt_line_grain', 'uniqueness', v_failed,
            CASE WHEN v_failed = 0 THEN 'PASS' ELSE 'FAIL' END,
            'Checks one row per (receipt_no, line_no) in mart.fct_sales');

    -- 6. UNIQUENESS: at most one current row per product_code in mart.dim_product
    SELECT count(*) INTO v_failed
    FROM (
        SELECT product_code
        FROM mart.dim_product
        WHERE is_current = true
        GROUP BY product_code
        HAVING count(*) > 1
    ) d;
    INSERT INTO audit.test_results (test_name, test_category, rows_failed, status, details)
    VALUES ('dim_product_single_current_version', 'uniqueness', v_failed,
            CASE WHEN v_failed = 0 THEN 'PASS' ELSE 'FAIL' END,
            'Checks each product_code has exactly one is_current = true row');

    -- 7. CONSISTENCY: line_amount = quantity * unit_price - discount_amount and valid SCD2 join
    SELECT count(*) INTO v_failed
    FROM mart.fct_sales f
    LEFT JOIN shared.dim_date d   ON d.date_key = f.date_key
    LEFT JOIN shared.dim_term t   ON t.term_key = f.term_key
    LEFT JOIN mart.dim_branch b   ON b.branch_key = f.branch_key
    LEFT JOIN mart.dim_product p  ON p.product_key = f.product_key
    LEFT JOIN mart.dim_customer c ON c.customer_key = f.customer_key
    WHERE f.line_amount <> (f.quantity * f.unit_price - f.discount_amount)
       OR d.date_key IS NULL OR t.term_key IS NULL OR b.branch_key IS NULL
       OR p.product_key IS NULL OR c.customer_key IS NULL
       OR f.sold_at < p.valid_from OR f.sold_at >= p.valid_to;
    INSERT INTO audit.test_results (test_name, test_category, rows_failed, status, details)
    VALUES ('fct_sales_math_and_fk_consistency', 'consistency', v_failed,
            CASE WHEN v_failed = 0 THEN 'PASS' ELSE 'FAIL' END,
            'Checks line_amount formula and referential + SCD2 period integrity');

    -- 8. CONSISTENCY: audit totals match (0 row diff and 0.00 peso diff)
    SELECT count(*) INTO v_failed
    FROM audit.v_audit_totals
    WHERE row_diff <> 0 OR peso_diff <> 0.00;
    INSERT INTO audit.test_results (test_name, test_category, rows_failed, status, details)
    VALUES ('audit_totals_source_equals_warehouse', 'consistency', v_failed,
            CASE WHEN v_failed = 0 THEN 'PASS' ELSE 'FAIL' END,
            'Checks source rows/pesos reconcile exactly with mart.fct_sales + rejects + dedups');

    -- Raise alert if any non-freshness test failed
    IF EXISTS (
        SELECT 1 FROM audit.test_results
        WHERE test_category <> 'freshness' AND status = 'FAIL'
          AND run_at >= now() - interval '1 minute'
    ) THEN
        INSERT INTO audit.alerts (alert_type, severity, message)
        VALUES ('DATA_QUALITY_TEST_FAILED', 'HIGH', 'One or more data-quality tests failed in audit.test_results');
        RAISE WARNING 'ALERT [DATA_QUALITY_TEST_FAILED]: Check audit.test_results for failing tests.';
    END IF;
END $$;

-- Evidence 1.7 & 1.8
SELECT test_id, test_name, test_category, rows_failed, status, details
FROM audit.test_results
ORDER BY test_id;

SELECT reject_reason, count(*) AS rejected_rows
FROM rej.rej_sales
GROUP BY reject_reason
ORDER BY rejected_rows DESC, reject_reason;

SELECT rej_id, receipt_no, line_no, sold_at, branch_code, product_code, txn_type, quantity, unit_price, line_total, reject_reason
FROM rej.rej_sales
ORDER BY rej_id
LIMIT 5;
