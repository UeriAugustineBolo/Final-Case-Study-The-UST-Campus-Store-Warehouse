# Runbook: Campus Store warehouse

| Field | Value |
|---|---|
| Database | `campus_store` (PostgreSQL 18 / 16+) |
| Repository | `campus-store-starter-kit/` |
| Role Owners | ETL Engineer (`01_staging`, `02_intermediate`, `03_marts/01-02`, `05_cdc`), Data Architect (`02_intermediate/03`, `03_marts/03`, `SCD2`), Data Steward (`04_tests`, `07_security`, `docs/06`), Query Analyst (`03_marts/04`, `06_analytics`), Performance Tuner (`EXPLAIN`, `08_ops`) |

## 1. Load (first time, ~5 seconds total)
```bash
createdb campus_store
psql -d campus_store -f source/01_campus_store_source.sql
psql -d campus_store -f sql/00_setup/01_schemas.sql
psql -d campus_store -f sql/00_setup/02_star_schema.sql
psql -d campus_store -f sql/01_staging/01_stage_source.sql
psql -d campus_store -f sql/02_intermediate/02_clean_dimensions.sql
psql -d campus_store -f sql/02_intermediate/01_clean_sales.sql
psql -d campus_store -f sql/02_intermediate/03_clean_enrollment.sql
psql -d campus_store -f sql/03_marts/01_load_dimensions.sql
psql -d campus_store -f sql/03_marts/03_shared_dimensions.sql
psql -d campus_store -f sql/03_marts/02_load_fct_sales.sql
psql -d campus_store -f sql/03_marts/04_metric_net_sales.sql
psql -d campus_store -f sql/04_tests/02_audit_totals.sql
psql -d campus_store -f sql/04_tests/01_data_quality_tests.sql
psql -d campus_store -f sql/04_tests/03_freshness_alert.sql
psql -d campus_store -f sql/07_security/01_row_level_security.sql
```
**Verify:** `audit.v_audit_totals` must show `row_diff = 0` and `peso_diff = 0.00` (Session 1: `8,780` fact rows, `1,467,081.20` net sales). All non-freshness rows in `audit.test_results` must be `PASS`.

## 2. Load new data (daily)
- **Watermark / SCD2 load:** If product prices changed, run `psql -d campus_store -f sql/05_cdc/03_scd2_product_price.sql`; otherwise run `psql -d campus_store -f sql/05_cdc/01_watermark_load.sql`.
- **Change log load:** Run `psql -d campus_store -f sql/05_cdc/02_change_log_load.sql` (processes `lsn > last_lsn` in order).
- **State tables:** Watermarks (`mart.fct_sales`, `stg.stg_sales`) and `last_lsn` (`src.sales_change_log`) are stored in `audit.watermarks`; deleted keys are stored in `audit.deleted_sales_keys`. Always run `sql/04_tests/02_audit_totals.sql` and `01_data_quality_tests.sql` after loading.

## 3. Run again / backfill a day
- **Full rerun:** Re-run `01_stage_source.sql` → `02_clean_dimensions.sql` → `01_clean_sales.sql` → `01_load_dimensions.sql` → `02_load_fct_sales.sql` → `02_change_log_load.sql`. Safe because loads use `ON CONFLICT (receipt_no, line_no) DO UPDATE ... WHERE source_updated_at < EXCLUDED.source_updated_at`, SCD2 checks `(product_code, valid_from)`, and `02_load_fct_sales.sql` skips tombstones in `audit.deleted_sales_keys`.
- **Backfill one day:** Run `psql -d campus_store -f sql/05_cdc/05_rerun_and_backfill.sql` (idempotent on `src.sales_reextract_20260317`; safe to run multiple times). Refresh `REFRESH MATERIALIZED VIEW mart.mv_branch_term_product_sales;` after backfills.

## 4. Back up
```bash
bash sql/08_ops/backup.sh   # runs: pg_dump -Fc -d campus_store -f sql/08_ops/campus_store.dump
```
Store `sql/08_ops/campus_store.dump` (gitignored). Schedule daily after the CDC + test run (~1.4 s, ~1.1 MB).

## 5. Restore
```bash
bash sql/08_ops/restore.sh  # pg_restore -d campus_store -n mart -t fct_sales --no-owner sql/08_ops/campus_store.dump
```
Drill timing: `pg_restore` took **552 ms**. Because `DROP TABLE mart.fct_sales CASCADE` drops dependent views/policies, `restore.sh` immediately re-runs `sql/03_marts/04_metric_net_sales.sql`, `sql/07_security/01_row_level_security.sql`, recreates `mart.mv_branch_term_product_sales`, and runs `sql/04_tests/02_audit_totals.sql` (`9,359` rows, `1,541,594.50` net sales).

## 6. When a test fails or data is stale
1. **Triage:** Data Steward inspects `audit.test_results` (`status = 'FAIL'`), `audit.alerts`, and `rej.rej_sales` / `rej.rej_enrollment`.
2. **Row-level rejects:** Bad source rows are quarantined automatically in `rej.rej_sales` with `reject_reason`; **continue** publishing valid rows while reporting the reject reasons to the POS/store owner.
3. **Stop the load** immediately if `audit.v_audit_totals` shows `row_diff <> 0` or `peso_diff <> 0.00`, or if `uniqueness`/`consistency` tests fail (`rows_failed > 0`), and notify the ETL Engineer + Data Architect before refreshing downstream marts.
4. **Stale branch feed:** `audit.alerts` flags any branch > 2 days behind `load_date` (e.g., `BKS-QPAV` in Session 1). Notify store IT/branch manager to re-export missing POS extracts and backfill via `05_rerun_and_backfill.sql`.
