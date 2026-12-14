#!/usr/bin/env bash
# One-time setup of a fresh, empty database:
#   app tables + access rules (sql/schema.sql), photo buckets (sql/storage.sql),
#   auto-logout job (sql/auto-logout-cron.sql), then your first admin login.
#
# Run from deploy/ after `docker compose up -d` shows every service healthy.
# Safe to re-run: the schema step is skipped if the tables already exist.
#
#   ./scripts/bootstrap.sh              # then prompts for the first admin login
#   ./scripts/bootstrap.sh --no-admin   # database only (CI creates its own admin)
set -euo pipefail
cd "$(dirname "$0")/.."

CREATE_ADMIN=true
[[ "${1:-}" == "--no-admin" ]] && CREATE_ADMIN=false

as_admin() { docker compose exec -T db psql -h localhost -U supabase_admin -d postgres -v ON_ERROR_STOP=1 -q "$@"; }
as_owner() { docker compose exec -T db psql -h localhost -U postgres       -d postgres -v ON_ERROR_STOP=1 -q; }

echo "==> Checking services"
# Same URLs the compose healthchecks use. Storage doesn't answer on
# "localhost" inside its own container; auth does.
docker compose exec -T storage wget -qO /dev/null http://storage:5000/status \
  || { echo "storage isn't ready yet; check 'docker compose ps'" >&2; exit 1; }
docker compose exec -T auth wget -qO /dev/null http://localhost:9999/health \
  || { echo "auth isn't ready yet; check 'docker compose ps'" >&2; exit 1; }

if [[ "$(as_admin -tAc "select to_regclass('public.church2') is not null")" == "t" ]]; then
  echo "==> App schema already present, skipping"
else
  echo "==> Creating app schema"
  as_owner < sql/schema.sql
fi

echo "==> Migrations"
./scripts/migrate.sh > /dev/null

echo "==> Photo buckets"
as_admin < sql/storage.sql 2>&1 | grep -v 'does not exist, skipping' || true

echo "==> Auto-logout job"
as_admin < sql/auto-logout-cron.sql > /dev/null

as_admin -c "notify pgrst, 'reload schema'"

$CREATE_ADMIN || { echo "==> Done (no admin login created)"; exit 0; }

echo
echo "==> Create your admin login"
exec ./scripts/create-user.sh --admin
