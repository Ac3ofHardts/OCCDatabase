#!/usr/bin/env bash
# One-time migration: copy schema + data (including auth users and their
# password hashes) from the Supabase cloud project into the local stack.
#
# Usage:
#   CLOUD_DB_URL='postgresql://postgres.<ref>:<password>@aws-0-<region>.pooler.supabase.com:5432/postgres' \
#     ./scripts/migrate-from-cloud.sh
#
# Get CLOUD_DB_URL from the cloud dashboard → Connect → "Session pooler"
# (the direct db.<ref>.supabase.co host is IPv6-only on most plans).
#
# Requirements on this host: Docker (the Supabase CLI runs pg_dump in a
# container) and Node 18+ for `npx`.
#
# Run it against a FRESH local database: the local stack started once and
# never used. It aborts on the first error and restores in one transaction,
# so a failure leaves the local DB unchanged.
set -euo pipefail

cd "$(dirname "$0")/.."
: "${CLOUD_DB_URL:?set CLOUD_DB_URL to the session-pooler connection string of the cloud project}"

set -a; source .env; set +a
DUMP_DIR="${DATA_DIR:-./volumes}/dumps/cloud-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DUMP_DIR"

supa() { npx --yes supabase@latest "$@"; }

echo "==> Dumping from cloud into $DUMP_DIR"
supa db dump --db-url "$CLOUD_DB_URL" -f "$DUMP_DIR/roles.sql"  --role-only
supa db dump --db-url "$CLOUD_DB_URL" -f "$DUMP_DIR/schema.sql"
supa db dump --db-url "$CLOUD_DB_URL" -f "$DUMP_DIR/data.sql"   --use-copy --data-only

ls -lh "$DUMP_DIR"

echo "==> Restoring into local db (single transaction)"
# The dumps directory is mounted at /dumps inside the db container.
IN_CONTAINER_DIR="/dumps/$(basename "$DUMP_DIR")"
docker compose exec -T db psql -h localhost -U supabase_admin -d postgres \
  --single-transaction --variable ON_ERROR_STOP=1 \
  --file "$IN_CONTAINER_DIR/roles.sql" \
  --file "$IN_CONTAINER_DIR/schema.sql" \
  --command 'SET session_replication_role = replica' \
  --file "$IN_CONTAINER_DIR/data.sql"

echo "==> Installing auto-logout cron job (replaces the edge function)"
docker compose exec -T db psql -h localhost -U supabase_admin -d postgres -v ON_ERROR_STOP=1 \
  < sql/auto-logout-cron.sql

echo "==> Reloading PostgREST schema cache"
docker compose exec -T db psql -h localhost -U supabase_admin -d postgres -c "NOTIFY pgrst, 'reload schema';"

cat <<EOF

Database restored. Users keep their passwords but must log in again,
because the JWT secret changed.

Next: copy Storage files (the DB now has the object rows but not the bytes):
  CLOUD_URL=https://<ref>.supabase.co CLOUD_SERVICE_KEY=<cloud service_role key> \\
    node scripts/migrate-storage.mjs
EOF
