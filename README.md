# UST Campus Store Warehouse

CSELEC1C Data Warehousing · Final Case Study (Group) · 100 points

This repository implements the **UST Campus Store** Kimball dimensional data warehouse in PostgreSQL across three sessions:
1. **Session 1:** Raw staging, cleaning/rejection rules, surrogate-key star schema load, shared conformed dimensions, audit-totals reconciliation, data-quality tests, and freshness alerting.
2. **Session 2:** Watermark CDC, LSN-ordered change-log CDC with delete tombstones, SCD Type 2 product price history, late-arriving sales + schema evolution (`order_channel`), idempotent reruns & 2026-03-17 backfill, a governed `mart.v_net_sales` metric view, analytical SQL (`ROLLUP`, `CUBE`, window functions), and summary-view `EXPLAIN (ANALYZE, BUFFERS)` tuning.
3. **Session 3:** PostgreSQL Row-Level Security (`branch_manager` roles), end-to-end lineage (`docs/06_lineage_template.md`), `pg_dump`/`pg_restore` recovery drill (`sql/08_ops/`), and one-page operational runbook (`docs/07_runbook_template.md`).

---

## Repository Layout

```text
├── docs/
│   ├── 01_business_questions.md
│   ├── 02_grain_and_star_schema.md
│   ├── 03_ADR-001_architecture.md       # ADR-001 + group ADRs (ADR-002..006)
│   ├── 04_source_data_dictionary.md
│   ├── 05_evidence_checklist.md
│   ├── 06_lineage_template.md           # Complete source-to-metric lineage
│   └── 07_runbook_template.md           # One-page operational runbook
├── evidence/
│   ├── session1/                        # Captured Session 1 query outputs
│   ├── session2/                        # Captured Session 2 query outputs
│   └── session3/                        # Captured Session 3 query outputs
├── source/                              # Raw SQL extracts (01..06) and CSVs
├── sql/
│   ├── 00_setup/                        # Schemas and star schema DDL
│   ├── 01_staging/                      # Raw text copies (stg.*) + audit tables
│   ├── 02_intermediate/                 # Cleaning, standardization, dedup, rejects
│   ├── 03_marts/                        # Dimensions, fact load, shared dims, net sales metric
│   ├── 04_tests/                        # DQ tests, audit totals query, freshness alert
│   ├── 05_cdc/                          # Watermark, change log, SCD2, late/new col, rerun/backfill
│   ├── 06_analytics/                    # Q1..Q6 + EXPLAIN (ANALYZE, BUFFERS)
│   ├── 07_security/                     # Row-level security roles and policies
│   └── 08_ops/                          # backup.sh, restore.sh, recovery drill log
└── GroupName_CampusStore.pdf            # Compiled evidence report
```

---

## Run Everything From Scratch (Fresh Laptop)

Ensure PostgreSQL 16+ (`psql`, `createdb`, `dropdb`, `pg_dump`, `pg_restore`) is installed and `PGUSER`/`PGPASSWORD` (or `.pgpass`) are configured. Run all commands from the repository root:

### 0. Initialize Database & Session 1 Source
```bash
dropdb --if-exists campus_store
createdb campus_store
psql -d campus_store -f source/01_campus_store_source.sql
psql -d campus_store -f sql/00_setup/01_schemas.sql
psql -d campus_store -f sql/00_setup/02_star_schema.sql
```

### 1. Session 1: Initial Load & Data Quality
```bash
psql -d campus_store -f sql/01_staging/01_stage_source.sql
psql -d campus_store -f sql/02_intermediate/02_clean_dimensions.sql
psql -d campus_store -f sql/02_intermediate/01_clean_sales.sql
psql -d campus_store -f sql/02_intermediate/03_clean_enrollment.sql
psql -d campus_store -f sql/03_marts/01_load_dimensions.sql
psql -d campus_store -f sql/03_marts/03_shared_dimensions.sql
psql -d campus_store -f sql/03_marts/02_load_fct_sales.sql
psql -d campus_store -f sql/04_tests/02_audit_totals.sql
psql -d campus_store -f sql/04_tests/01_data_quality_tests.sql
psql -d campus_store -f sql/04_tests/03_freshness_alert.sql
```

### 2. Session 2: Change Handling & Analytics
Run each source delta file **once**, in order, followed by its warehouse script:
```bash
# 2a. Watermark CDC (May 2-7)
psql -d campus_store -f source/02_source_changes_to_may07.sql
psql -d campus_store -f sql/05_cdc/01_watermark_load.sql
psql -d campus_store -f sql/04_tests/02_audit_totals.sql

# 2b. Change log CDC (May 8-14) + idempotency check
psql -d campus_store -f source/03_change_log_may08_to_14.sql
psql -d campus_store -f sql/05_cdc/02_change_log_load.sql
psql -d campus_store -f sql/05_cdc/02_change_log_load.sql
psql -d campus_store -f sql/04_tests/02_audit_totals.sql

# 2c. SCD Type 2 on product price (May 15-16)
psql -d campus_store -f source/04_price_change_may15.sql
psql -d campus_store -f sql/05_cdc/03_scd2_product_price.sql
psql -d campus_store -f sql/04_tests/02_audit_totals.sql

# 2d. Late sales + new column order_channel (May 18-19)
psql -d campus_store -f source/05_late_sales_and_new_column_may19.sql
psql -d campus_store -f sql/05_cdc/04_late_data_and_new_column.sql
psql -d campus_store -f sql/04_tests/02_audit_totals.sql

# 2e. Full rerun idempotency check (totals & deleted keys unchanged)
psql -d campus_store -f sql/01_staging/01_stage_source.sql
psql -d campus_store -f sql/02_intermediate/02_clean_dimensions.sql
psql -d campus_store -f sql/02_intermediate/01_clean_sales.sql
psql -d campus_store -f sql/03_marts/01_load_dimensions.sql
psql -d campus_store -f sql/03_marts/02_load_fct_sales.sql
psql -d campus_store -f sql/05_cdc/02_change_log_load.sql
psql -d campus_store -f sql/05_cdc/05_rerun_and_backfill.sql

# 2f. Backfill 2026-03-17 (run twice to verify idempotency)
psql -d campus_store -f source/06_reextract_2026-03-17.sql
psql -d campus_store -f sql/05_cdc/05_rerun_and_backfill.sql
psql -d campus_store -f sql/05_cdc/05_rerun_and_backfill.sql
psql -d campus_store -f sql/04_tests/02_audit_totals.sql

# 2g. Governed metric + Analytical SQL + Plan tuning
psql -d campus_store -f sql/03_marts/04_metric_net_sales.sql
psql -d campus_store -f sql/06_analytics/business_questions.sql
```

### 3. Session 3: Governance & Recovery
```bash
# Row-level security + role isolation verification
psql -d campus_store -f sql/07_security/01_row_level_security.sql

# Backup & recovery drill
bash sql/08_ops/backup.sh
psql -d campus_store -c "DROP TABLE mart.fct_sales CASCADE;"
bash sql/08_ops/restore.sh
```
