#!/usr/bin/env bash
# Nightly backup: compressed logical dump of the whole database, plus a tarball
# of uploaded Storage files. Keeps the last $KEEP_DAYS days.
#
# Install (as the user that owns the deploy dir):
#   crontab -e
#   30 2 * * * /path/to/OCCDatabase/deploy/scripts/backup.sh >> /var/log/occ-backup.log 2>&1
#
# Restore a DB dump into a fresh stack:
#   docker compose exec -T db pg_restore -h localhost -U supabase_admin -d postgres --clean --if-exists \
#     < "$BACKUP_DIR/db-YYYYmmdd-HHMMSS.dump"
#
# Copy backups off this machine too (rsync/rclone to another host or cloud
# bucket). A backup on the same disk won't survive that disk failing.
set -euo pipefail

cd "$(dirname "$0")/.."
set -a; source .env; set +a

DATA_DIR="${DATA_DIR:-./volumes}"
BACKUP_DIR="${BACKUP_DIR:-$DATA_DIR/backups}"
KEEP_DAYS="${KEEP_DAYS:-30}"
TS=$(date +%Y%m%d-%H%M%S)
mkdir -p "$BACKUP_DIR"

echo "[$(date -Is)] backup start"

# Custom-format dump: compressed, and lets you restore single tables
docker compose exec -T db pg_dump -h localhost -U supabase_admin -d postgres -Fc \
  > "$BACKUP_DIR/db-$TS.dump.partial"
mv "$BACKUP_DIR/db-$TS.dump.partial" "$BACKUP_DIR/db-$TS.dump"

tar -C "$DATA_DIR" -czf "$BACKUP_DIR/storage-$TS.tar.gz" storage

# pgsodium/vault root key lives in the db-config volume; without it, encrypted
# columns in a restored DB can't be decrypted.
docker compose exec -T db cat /etc/postgresql-custom/pgsodium_root.key \
  > "$BACKUP_DIR/pgsodium_root-$TS.key" 2>/dev/null || true
chmod 600 "$BACKUP_DIR"/*-"$TS".* 2>/dev/null || true

find "$BACKUP_DIR" -type f -mtime +"$KEEP_DAYS" -delete

echo "[$(date -Is)] backup done: $(du -sh "$BACKUP_DIR" | cut -f1) in $BACKUP_DIR"
