#!/bin/sh
set -eu

BACKUP_DIR="/opt/quillore-sync/backups"
mkdir -p "$BACKUP_DIR"
STAMP="$(date +%Y%m%d)"
TMP_FILE="$BACKUP_DIR/quillore-${STAMP}.dump.tmp"
OUT_FILE="$BACKUP_DIR/quillore-${STAMP}.dump"

docker exec quillore-postgres pg_dump -U quillore_admin -d quillore -Fc > "$TMP_FILE"
mv "$TMP_FILE" "$OUT_FILE"

find "$BACKUP_DIR" -name 'quillore-*.dump' -type f -mtime +14 -delete
