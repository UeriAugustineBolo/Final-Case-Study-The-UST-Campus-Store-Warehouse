#!/usr/bin/env bash
set -euo pipefail

# Restore mart.fct_sales from custom-format pg_dump and re-apply dependent views,
# materialized views, RLS policies, and role grants removed by DROP ... CASCADE.
DB_NAME="${DB_NAME:-campus_store}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
BACKUP_FILE="${1:-${SCRIPT_DIR}/campus_store.dump}"

echo "Restoring mart.fct_sales into ${DB_NAME} from ${BACKUP_FILE}..."
START_TS=$(date +%s%N)
pg_restore -d "${DB_NAME}" -n mart -t fct_sales --no-owner "${BACKUP_FILE}"
END_TS=$(date +%s%N)
ELAPSED_MS=$(( (END_TS - START_TS) / 1000000 ))
echo "pg_restore completed in ${ELAPSED_MS} ms."

echo "Re-applying dependent views, RLS policies, grants, and summary materialized view..."
psql -d "${DB_NAME}" -f "${REPO_ROOT}/sql/03_marts/04_metric_net_sales.sql"
psql -d "${DB_NAME}" -f "${REPO_ROOT}/sql/07_security/01_row_level_security.sql"
psql -d "${DB_NAME}" -c "
CREATE MATERIALIZED VIEW IF NOT EXISTS mart.mv_branch_term_product_sales AS
SELECT b.branch_code, t.term_code, p.product_code, p.product_name,
       sum(v.signed_quantity) AS net_units, sum(v.net_sales) AS net_sales
FROM mart.v_net_sales v
JOIN mart.dim_branch b ON b.branch_key = v.branch_key
JOIN shared.dim_term t ON t.term_key = v.term_key
JOIN mart.dim_product p ON p.product_key = v.product_key
GROUP BY b.branch_code, t.term_code, p.product_code, p.product_name;
ANALYZE mart.mv_branch_term_product_sales;
"

echo "Post-restore verification:"
psql -d "${DB_NAME}" -f "${REPO_ROOT}/sql/04_tests/02_audit_totals.sql"
