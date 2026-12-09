# ADR-001: Architecture of the Campus Store mart

**Status:** Accepted (given). **Date:** November 2026. **Decided by:** the course, for all groups.

## Context

The store's point-of-sale (POS) system keeps only current data and exports it with problems:
mixed date formats, repeated rows, codes typed in different ways. The manager needs trusted sales
numbers by branch, product, term and buyer type, and a history of prices. The team is 4 to 5 students,
on laptops, with free tools, for three lab sessions. The same patterns will be reused in the Course Project,
where six marts must join through shared dimensions.

## Decision

1. **Kimball dimensional mart.** One star schema for one business process (retail sales), at the grain of one receipt line.
2. **ELT inside PostgreSQL 16.** Load the source as it is, then clean and transform with SQL in the database. dbt is allowed; the layers stay the same.
3. **Three layers.** `stg` (source copy, unchanged) → `int` (cleaned, typed, conformed) → `mart` (dimensions and facts). Rejected rows go to `rej`. Load logs, watermarks and test results go to `audit`.
4. **Conformed dimensions in their own schema.** `shared.dim_date`, `dim_term`, `dim_student`, `dim_program`, `dim_college` are built once and reused by every mart.
5. **Type 2 history for product price.** The source overwrites prices; the warehouse keeps each price period.
6. **Loads can be run again safely.** A fact row is identified by `receipt_no` + `line_no`. Loading the same data twice must give the same result.
7. **Bad rows are rejected, not dropped and not guessed.** Every rejected row is kept with a reason.
8. **Security in the database.** Row-level security is done in PostgreSQL, so it holds under any dashboard tool.

## Options that were not chosen

| Option | Why not here |
|---|---|
| Inmon: a normalized enterprise warehouse first, marts later | Too much modeling before any answer; three sessions is not enough |
| Data Vault (hubs, links, satellites) | Good for many changing sources and audit needs; too many tables for one small source |
| One big table | Fast to build, but no shared dimensions for the project and no clean place for price history |
| ETL outside the database | Extra tools to install; SQL in PostgreSQL is what the class already knows |

## What this decision costs

- Queries need joins. That is accepted; the tables are small.
- Type 2 makes the product lookup depend on the sale time. Late sales must be checked.
- Shared dimensions need agreed standards (see `02_grain_and_star_schema.md`).

## Decisions left to your group

### ADR-002: Plain SQL scripts inside PostgreSQL (over dbt)
**Status:** Accepted. We use modular, numbered PostgreSQL SQL scripts (`sql/00_setup/` through `sql/08_ops/`) executed via `psql` instead of dbt. Every group member already has PostgreSQL and `psql` installed with no Python/dbt dependency conflicts, and PostgreSQL features we rely on directly (PL/pgSQL exception-safe date parsing, `ON CONFLICT DO UPDATE` with `(xmax = 0)` insert/update telemetry, `MATERIALIZED VIEW`, and native Row-Level Security) are clearest in native SQL. The three-layer folder layout (`01_staging`, `02_intermediate`, `03_marts`) preserves the exact same separation of concerns as dbt.

### ADR-003: Placement of the new `order_channel` column
**Status:** Accepted. After the May 18 POS upgrade (`source/05_late_sales_and_new_column_may19.sql`), `order_channel` (`COUNTER` or `PREORDER_APP`) is added directly to `mart.fct_sales` via `ALTER TABLE mart.fct_sales ADD COLUMN IF NOT EXISTS order_channel text` as a degenerate/transaction-level attribute alongside `payment_method`. Staging (`stg.stg_sales`) and intermediate (`int.int_sales`) detect the column dynamically via `information_schema.columns` so scripts remain backward-compatible before the upgrade. Pre-upgrade rows keep `order_channel = NULL` (never guessed) and remain valid.

### ADR-004: Handling change-log deletes (`op = 'D'`) across reruns
**Status:** Accepted. When `sql/05_cdc/02_change_log_load.sql` processes a delete event (`op = 'D'`) from `src.sales_change_log`, it physically deletes the row from `mart.fct_sales` (so voided/deleted sales never appear in `mart.v_net_sales` or `audit.v_audit_totals`) **and** records the `(receipt_no, line_no, deleted_lsn, deleted_at)` tombstone in `audit.deleted_sales_keys`. Because `src.sales` is never edited by the change log, full pipeline reruns (`02_load_fct_sales.sql`) join against `audit.deleted_sales_keys` and skip any source row with `source_updated_at <= deleted_at`, ensuring deleted rows never reappear.

### ADR-005: Conflict resolution rules when source rows disagree
**Status:** Accepted.
- **Receipt lines (`src.sales`):** Exact duplicate rows are collapsed (`keep 1`). When two rows share `(receipt_no, line_no)` with different values, the row with the newest `updated_at` (tie-broken by `ctid DESC`) wins; older superseded versions are logged in `int.int_sales_dedup_removed`.
- **Students (`src.enroll_students`):** After normalizing `student_id` (`upper(trim())`), conflicting rows for the same student (e.g., `S2024005`, `S2024031`) resolve to the highest valid `year_level` (`1..5`), tie-broken by latest source row (`ctid DESC`).
- **Courses (`src.enroll_courses`):** Conflicting course rows (`CS201`, `CS102`, `ENGR102`) resolve to the row with the most complete non-null metadata (`course_title`, `units`, `college_code`), tie-broken by `ctid DESC`.
- **Enrollments (`src.enroll_enrollments`):** Duplicate `(student_id, course_code, term_code)` rows prefer `DROPPED` status (reflecting a later drop action), then latest `enrollment_date`, then `ctid DESC`.

### ADR-006: Additions to the given tables
**Status:** Accepted. No given columns were renamed or removed, and the grain (`receipt_no + line_no`) is unchanged. Additions:
- `mart.fct_sales.order_channel text`: added in Session 2 task 3 for the POS upgrade.
- `mart.v_net_sales` (with `security_invoker = true`): single governed net-sales metric view (Session 2 task 7).
- `mart.mv_branch_term_product_sales`: summary materialized view for Q3 performance optimization (Session 2 task 6).
- `mart.branch_manager_access`: role-to-branch lookup table backing the generic RLS policy on `mart.fct_sales` (Session 3 task 1).
- Supporting pipeline tables in `stg`, `int`, `rej` (`rej_sales`, `rej_enrollment`), and `audit` (`load_log`, `watermarks`, `cleaning_rules_log`, `test_results`, `alerts`, `deleted_sales_keys`, `v_audit_totals`).
