# Session 3, task 3: Backup and recovery drill

Lead: Performance Tuner, with the ETL Engineer.

Automation scripts in this folder:
- `sql/08_ops/backup.sh`
- `sql/08_ops/restore.sh`

## Drill Execution Log

1. **Before backup:**
   - `mart.fct_sales` row count: **9,359**
   - `mart.v_net_sales` net sales total: **1,541,594.50**
2. **Backup command, size, and timing:**
   - Command: `pg_dump -Fc -d campus_store -f sql/08_ops/campus_store.dump`
   - File size: **1,150,477 bytes (1,123.51 KB)**
   - Elapsed time: **1,434 ms**
3. **Intentional failure:**
   - Command: `DROP TABLE mart.fct_sales CASCADE;`
   - Cascade dropped 3 dependent objects: `audit.v_audit_totals`, `mart.v_net_sales`, and `mart.mv_branch_term_product_sales`, plus the RLS policies (`branch_manager_own_branch`, `store_manager_all_branches`) and role grants on `mart.fct_sales`.
4. **Restore command and timing:**
   - Command: `pg_restore -d campus_store -n mart -t fct_sales --no-owner sql/08_ops/campus_store.dump`
   - Elapsed time: **552.1 ms**
5. **What had to be re-created after `pg_restore`:**
   - Selective table restore (`-t fct_sales`) brought back the 9,359 rows, primary key, unique constraint, and foreign keys, but did **not** recreate dropped dependent views, RLS policies (`pg_policy` had 0 rows), or grants.
   - Re-ran:
     1. `sql/03_marts/04_metric_net_sales.sql` (recreates `mart.v_net_sales`)
     2. `sql/07_security/01_row_level_security.sql` (re-enables RLS, policies, and role grants)
     3. `CREATE MATERIALIZED VIEW mart.mv_branch_term_product_sales` + `ANALYZE`
     4. `sql/04_tests/02_audit_totals.sql` (recreates `audit.v_audit_totals` and verifies totals)
6. **After restore verification:**
   - `mart.fct_sales` row count: **9,359** (`row_diff = 0`)
   - `mart.v_net_sales` net sales total: **1,541,594.50** (`peso_diff = 0.00`)
   - RLS verified: `mgr_bks_main` sees `1,915` rows (`615,484.50`), `mgr_cnt_carp` sees `2,716` rows (`170,271.00`), `postgres` sees `9,359` rows (`1,541,594.50`).
