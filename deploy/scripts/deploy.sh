#!/usr/bin/env bash
# Roll the server forward to a newer commit of main:
#   fast-forward the checkout -> dump the database -> rebuild the frontend ->
#   apply migrations -> restart whatever changed -> smoke-check.
#
#   ./scripts/deploy.sh              # latest origin/main
#   ./scripts/deploy.sh <commit-sha> # a specific commit that is on main
#
# /usr/local/sbin/occ-autodeploy (installed by install-autodeploy.sh) calls
# this when a new commit on main passes CI; you can also run it by hand from deploy/.
# Refuses to run if tracked files in the checkout have local edits.
set -euo pipefail

# Everything is inside main() so bash has read the whole file before
# `git merge` replaces it on disk mid-run.
main() {
  cd "$(dirname "$0")/.."
  local target=${1:-origin/main}
  [[ "$target" == origin/main || "$target" =~ ^[0-9a-f]{40}$ ]] \
    || { echo "usage: $0 [<40-char commit sha>]" >&2; exit 1; }
  [[ -f .env ]] || { echo "No deploy/.env here; is this the live install?" >&2; exit 1; }

  echo "==> Updating checkout"
  if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
    echo "Tracked files have local changes; commit or discard them first:" >&2
    git status --short --untracked-files=no >&2
    exit 1
  fi
  git fetch --quiet origin main
  git merge-base --is-ancestor "$target" origin/main \
    || { echo "$target is not on origin/main; refusing to deploy it" >&2; exit 1; }
  local before after
  before=$(git rev-parse --short HEAD)
  git merge --ff-only --quiet "$target"   # an older sha than HEAD is a no-op, never a rollback
  after=$(git rev-parse --short HEAD)
  echo "    $before -> $after"

  set -a; source .env; set +a

  echo "==> Pre-deploy database dump"
  local dir="${BACKUP_DIR:-${DATA_DIR:-./volumes}/backups}" ts
  ts=$(date +%Y%m%d-%H%M%S)
  mkdir -p "$dir"
  docker compose exec -T db pg_dump -h localhost -U supabase_admin -d postgres -Fc \
    > "$dir/predeploy-$ts.dump.partial"
  mv "$dir/predeploy-$ts.dump.partial" "$dir/predeploy-$ts.dump"
  chmod 600 "$dir/predeploy-$ts.dump"
  # keep the 5 newest pre-deploy dumps (nightly backup.sh dumps are separate)
  ls -1t "$dir"/predeploy-*.dump 2>/dev/null | tail -n +6 | xargs -r rm -f
  echo "    $dir/predeploy-$ts.dump"

  echo "==> Building frontend"
  docker compose build --quiet app

  echo "==> Migrations"
  docker compose up -d --wait db
  ./scripts/migrate.sh

  echo "==> Starting services"
  docker compose up -d --wait --wait-timeout 300 --remove-orphans

  echo "==> Smoke check"
  docker compose exec -T caddy wget -qO /dev/null http://app:8080/ \
    || { echo "frontend isn't answering" >&2; exit 1; }
  docker compose exec -T caddy wget -qO /dev/null http://auth:9999/health \
    || { echo "auth isn't answering" >&2; exit 1; }

  docker image prune -f > /dev/null
  echo "Deployed $after."
}

main "$@"
