#!/usr/bin/env bash
set -euo pipefail

# Backup Campus Store warehouse in PostgreSQL custom format (-Fc)
DB_NAME="${DB_NAME:-campus_store}"
BACKUP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_FILE="${1:-${BACKUP_DIR}/campus_store.dump}"

echo "Starting backup of ${DB_NAME} -> ${BACKUP_FILE}..."
START_TS=$(date +%s%N)
pg_dump -Fc -d "${DB_NAME}" -f "${BACKUP_FILE}"
END_TS=$(date +%s%N)
ELAPSED_MS=$(( (END_TS - START_TS) / 1000000 ))

ls -lh "${BACKUP_FILE}"
echo "Backup completed in ${ELAPSED_MS} ms."
