#!/usr/bin/env bash
# Apply database fixes in sql/migrations/ to an existing install, in order.
# Every migration is idempotent, so re-running this is always safe.
#
#   ./scripts/migrate.sh        (from deploy/, with the stack up)
set -euo pipefail
cd "$(dirname "$0")/.."

shopt -s nullglob
files=(sql/migrations/*.sql)
(( ${#files[@]} )) || { echo "No migrations."; exit 0; }

for f in "${files[@]}"; do
  echo "==> $(basename "$f")"
  docker compose exec -T db psql -h localhost -U postgres -d postgres -v ON_ERROR_STOP=1 -q < "$f"
done
echo "Done."
