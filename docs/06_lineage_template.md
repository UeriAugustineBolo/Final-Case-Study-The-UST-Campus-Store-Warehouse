# Lineage: from source files to the governed net sales metric

Column trace example (`line_total` → `line_amount` → `net_sales`):
- `src.sales.line_total` (`text`) → copied unchanged into `stg.stg_sales.line_total` (`01_stage_source.sql` / `01_watermark_load.sql`)
- → stripped of currency labels/commas, cast to `numeric(12,2)`, validated against `quantity * unit_price - discount`, and deduplicated into `int.int_sales.line_amount` (`01_clean_sales.sql`; failures sent to `rej.rej_sales`)
- → loaded with surrogate keys (`date_key`, `term_key`, `branch_key`, `product_key`, `customer_key`) into `mart.fct_sales.line_amount` (`02_load_fct_sales.sql`, `01_watermark_load.sql`, `02_change_log_load.sql`, `05_rerun_and_backfill.sql`)
- → signed by `txn_type` (`+line_amount` for `SALE`, `-line_amount` for `REFUND`) in `mart.v_net_sales.net_sales` (`04_metric_net_sales.sql`)
- → consumed by all analytical queries Q1–Q6 (`sql/06_analytics/business_questions.sql`) and `mart.mv_branch_term_product_sales`.

```mermaid
flowchart LR
    S1["source/01..06 SQL files"] -->|psql load| SRC["src.* (sales, products, branches, customers, academic_calendar, enroll_*, sales_change_log, sales_reextract_20260317)"]
    SRC -->|"01_stage_source.sql (raw copy, all text)"| STG["stg.stg_*"]
    SRC -->|"01_watermark_load.sql (updated_at > watermark)"| STG
    SRC -->|"02_change_log_load.sql (I/U/D by lsn)"| FCT["mart.fct_sales"]
    SRC -->|"05_rerun_and_backfill.sql (2026-03-17 reextract)"| FCT

    STG -->|"01_clean_sales.sql (fix codes/dates/prices, dedup)"| INT_S["int.int_sales"]
    STG -->|"01_clean_sales.sql (failing rows)"| REJ["rej.rej_sales"]
    STG -->|"02_clean_dimensions.sql"| INT_D["int.int_branches, int_products, int_customers"]
    STG -->|"03_clean_enrollment.sql (5 colleges, S+7 digits)"| INT_E["int.int_colleges, int_programs, int_students"]
    STG -->|"03_clean_enrollment.sql (invalid enrollments)"| REJ_E["rej.rej_enrollment"]

    INT_D -->|"01_load_dimensions.sql (SCD2 product price)"| DIMS["mart.dim_branch, dim_product, dim_customer + shared.dim_date, dim_term"]
    INT_E -->|"03_shared_dimensions.sql"| SHARED["shared.dim_college, dim_program, dim_student"]
    INT_S -->|"02_load_fct_sales.sql (SK lookup + tombstone check)"| FCT
    DIMS --> FCT

    FCT -->|"04_metric_net_sales.sql (security_invoker view)"| METRIC["mart.v_net_sales (net_sales)"]
    SHARED --> ANL["sql/06_analytics/business_questions.sql (Q1-Q6)"]
    DIMS --> ANL
    METRIC --> ANL
    METRIC -->|"materialized summary"| MV["mart.mv_branch_term_product_sales"]
    MV --> ANL
```

## Arrow-by-Arrow Transformation Summary

| From → To | Script | What changes |
|---|---|---|
| `source/*.sql` → `src.*` | `source/01`–`06` | Loads raw text tables and incremental/change-log events |
| `src.*` → `stg.stg_*` | `sql/01_staging/01_stage_source.sql` | Unchanged text copy + `batch_id`, `staged_at`; initializes `audit.watermarks` |
| `stg.stg_sales` → `int.int_sales` / `rej.rej_sales` | `sql/02_intermediate/01_clean_sales.sql` | Uppercase/trim codes, parse 3 `sold_at` formats, strip `PHP`/commas, default discount `0`, reject invalid rows, dedup exact & conflicting lines |
| `stg.stg_{branches,products,customers}` → `int.*` | `sql/02_intermediate/02_clean_dimensions.sql` | Normalize codes, default empty category to `Uncategorized`, deduplicate |
| `stg.stg_enroll_*` → `int.*` / `rej.rej_enrollment` | `sql/02_intermediate/03_clean_enrollment.sql` | Standardize 5 college codes (`CCS, CoE, CBA, CAL, CoS`), `S`+7 digits, term codes |
| `int.*` → `mart.dim_*`, `shared.dim_*` | `sql/03_marts/01_load_dimensions.sql`, `03_shared_dimensions.sql` | Generates warehouse surrogate keys, `-1` unknown/no-term rows, 365-day `dim_date`, SCD Type 2 on `dim_product` |
| `int.int_sales` → `mart.fct_sales` | `sql/03_marts/02_load_fct_sales.sql` | Surrogate key lookups (SCD2 by `sold_at`), respects `audit.deleted_sales_keys`, idempotent upsert |
| `src.sales` / `sales_change_log` / `reextract` → `mart.fct_sales` | `sql/05_cdc/01`–`05` | Incremental watermark load, LSN-ordered I/U/D + tombstones, SCD2 price updates, `order_channel` evolution, backfill |
| `mart.fct_sales` → `mart.v_net_sales` | `sql/03_marts/04_metric_net_sales.sql` | Defines `net_sales = SALE line_amount - REFUND line_amount` with `security_invoker = true` |
| `mart.v_net_sales` → Q1–Q6 / `mv_branch_term_product_sales` | `sql/06_analytics/business_questions.sql` | ROLLUP, CUBE, window rankings/LAG/moving avg, exam-week & college spend, SCD2 price split |
