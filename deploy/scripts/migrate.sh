#!/usr/bin/env bash
# Apply database fixes in sql/migrations/ to an existing install, in order.
# Every migration is idempotent, so re-running this is always safe.
#
#   ./scripts/migrate.sh        (from deploy/, with the stack up)
#
# Files ending in .admin.sql run as supabase_admin (they need extensions such
# as Vault or pg_net); the rest run as postgres, which owns the app tables.
#
# Afterwards, copies the service-role key and public URL from .env into
# Vault for the member-invite trigger. Re-run after changing either in .env.
set -euo pipefail
cd "$(dirname "$0")/.."

shopt -s nullglob
files=(sql/migrations/*.sql)
(( ${#files[@]} )) || { echo "No migrations."; exit 0; }

for f in "${files[@]}"; do
  role=postgres
  [[ "$f" == *.admin.sql ]] && role=supabase_admin
  echo "==> $(basename "$f")"
  if ! out=$(docker compose exec -T db psql -h localhost -U "$role" -d postgres -v ON_ERROR_STOP=1 -q < "$f" 2>&1); then
    printf '%s\n' "$out" >&2
    echo "Migration $(basename "$f") failed." >&2
    exit 1
  fi
  # Hide idempotency chatter ("already exists, skipping" etc.)
  printf '%s\n' "$out" | grep -v -e 'NOTICE:' -e '^$' || true
done

echo "==> Invite settings -> Vault"
set -a; source .env; set +a
# Validate before embedding in SQL: a JWT and a URL never need quotes
[[ "${SERVICE_ROLE_KEY:-}" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "SERVICE_ROLE_KEY missing or malformed in .env" >&2; exit 1; }
[[ "${PUBLIC_URL:-}" =~ ^https?://[A-Za-z0-9.:/-]+$ ]] || { echo "PUBLIC_URL missing or malformed in .env" >&2; exit 1; }
# Sent on stdin, so the key never appears in a process list
docker compose exec -T db psql -h localhost -U supabase_admin -d postgres -v ON_ERROR_STOP=1 -q -o /dev/null <<SQL
select private.set_secret('occ_service_role_key', '${SERVICE_ROLE_KEY}');
select private.set_secret('occ_site_url', '${PUBLIC_URL%/}');
SQL

echo "Done."
