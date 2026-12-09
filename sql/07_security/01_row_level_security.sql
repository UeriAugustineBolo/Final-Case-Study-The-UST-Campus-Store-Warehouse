-- SESSION 3, task 1: Row-level security                        Lead: Data Steward
-- Creates a branch_manager group role + per-branch login roles (mgr_bks_main, mgr_bks_qpav,
-- mgr_cnt_carp, mgr_cnt_tyk) and ONE generic RLS policy on mart.fct_sales.
-- mart.v_net_sales uses security_invoker = true so RLS holds whether querying fct_sales or the metric view.
\set ON_ERROR_STOP on

-- 1. Role-to-branch mapping table (supports any branch without adding new policies)
CREATE TABLE IF NOT EXISTS mart.branch_manager_access (
    role_name   text PRIMARY KEY,
    branch_code text NOT NULL REFERENCES mart.dim_branch (branch_code)
);

INSERT INTO mart.branch_manager_access (role_name, branch_code) VALUES
    ('mgr_bks_main', 'BKS-MAIN'),
    ('mgr_bks_qpav', 'BKS-QPAV'),
    ('mgr_cnt_carp', 'CNT-CARP'),
    ('mgr_cnt_tyk',  'CNT-TYK')
ON CONFLICT (role_name) DO UPDATE SET branch_code = EXCLUDED.branch_code;

-- 2. Roles (idempotent)
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'branch_manager') THEN
        CREATE ROLE branch_manager NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'store_manager') THEN
        CREATE ROLE store_manager NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mgr_bks_main') THEN
        CREATE ROLE mgr_bks_main LOGIN PASSWORD 'mgr_pass' IN ROLE branch_manager;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mgr_bks_qpav') THEN
        CREATE ROLE mgr_bks_qpav LOGIN PASSWORD 'mgr_pass' IN ROLE branch_manager;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mgr_cnt_carp') THEN
        CREATE ROLE mgr_cnt_carp LOGIN PASSWORD 'mgr_pass' IN ROLE branch_manager;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mgr_cnt_tyk') THEN
        CREATE ROLE mgr_cnt_tyk  LOGIN PASSWORD 'mgr_pass' IN ROLE branch_manager;
    END IF;
END $$;

-- 3. Grants (least-privilege read-only access to mart and shared schemas)
GRANT USAGE ON SCHEMA mart, shared TO branch_manager, store_manager;
GRANT SELECT ON ALL TABLES IN SCHEMA mart   TO branch_manager, store_manager;
GRANT SELECT ON ALL TABLES IN SCHEMA shared TO branch_manager, store_manager;

-- 4. Enable Row-Level Security and create ONE policy for all branch managers
ALTER TABLE mart.fct_sales ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS branch_manager_own_branch ON mart.fct_sales;
CREATE POLICY branch_manager_own_branch ON mart.fct_sales
    AS PERMISSIVE
    FOR SELECT
    TO branch_manager
    USING (
        branch_key IN (
            SELECT b.branch_key
            FROM mart.dim_branch b
            JOIN mart.branch_manager_access a ON a.branch_code = b.branch_code
            WHERE a.role_name = current_user
        )
    );

DROP POLICY IF EXISTS store_manager_all_branches ON mart.fct_sales;
CREATE POLICY store_manager_all_branches ON mart.fct_sales
    AS PERMISSIVE
    FOR SELECT
    TO store_manager
    USING (true);

-- 5. Evidence 3.1: Same query run as owner (postgres), mgr_bks_main, and mgr_cnt_carp
\echo '=== As table owner (postgres - bypasses RLS) ==='
SELECT current_user, count(*) AS visible_rows, sum(net_sales) AS visible_net_sales
FROM mart.v_net_sales;

\echo '=== As mgr_bks_main (BKS-MAIN only) ==='
SET ROLE mgr_bks_main;
SELECT current_user, count(*) AS visible_rows, sum(net_sales) AS visible_net_sales
FROM mart.v_net_sales;
SELECT b.branch_code, count(*) AS rows, sum(v.net_sales) AS net_sales
FROM mart.v_net_sales v
JOIN mart.dim_branch b ON b.branch_key = v.branch_key
GROUP BY b.branch_code;
RESET ROLE;

\echo '=== As mgr_cnt_carp (CNT-CARP only) ==='
SET ROLE mgr_cnt_carp;
SELECT current_user, count(*) AS visible_rows, sum(net_sales) AS visible_net_sales
FROM mart.v_net_sales;
SELECT b.branch_code, count(*) AS rows, sum(v.net_sales) AS net_sales
FROM mart.v_net_sales v
JOIN mart.dim_branch b ON b.branch_key = v.branch_key
GROUP BY b.branch_code;
RESET ROLE;
