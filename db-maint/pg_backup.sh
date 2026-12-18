#!/bin/bash
#
# Database Backup Script
#
# Dumps brookfield_prod, splitleague_prod, lmslocal_prod, nook_prod and venuemanager
# (the last three added 2026-12-08), gzips them, uploads to Google
# Drive (brookfieldcomfort@gmail.com), then prunes both copies. It also runs the
# encrypted secrets backup and the server config snapshot for the rebuild guide
# (/root/server-rebuild: secrets-backup.sh, snapshot.sh; 2026-12-09).
# It also mirrors venuemanager's uploaded media (/apps/media/venuemanager) to Drive
# ServerBackups/media-venuemanager, keeping deleted files 10 days (2026-12-18).
# (venuemanager was called pubweb until 2026-12-18: older dumps are named pubweb_backup_*.)
#
#   Local:  /apps/backups          -- 3 days
#   Drive:  bcgoogle:ServerBackups -- 10 days
#
# Backups live outside the git checkout -- they are not source code.
#
# EVERY step is checked and the script exits non-zero if anything fails. Do not
# make this silent again: the Drive token expired in Apr 2026 and rclone's errors
# were ignored, so the script printed "Backup complete" every night for 109 days
# while nothing was reaching Drive.
#
# REPORTS TO BCLOG (2026-11-08): the crontab has no MAILTO, so cron's own failure
# mail went to a server mailbox nobody reads — a non-zero exit alone was still
# silent. Every run now ends with one bclog row in brookfield_prod (section
# 'Backup', workstation 'Scheduler'): "OK: ..." or "FAILED: ...". bcweb's
# dashboard reads it (GET /backup-last) and shows a warning when the last run
# failed or no good backup has been recorded for 2 days.
#

set -u

BACKUP_DIR="/apps/backups"
REMOTE="bcgoogle:ServerBackups"
LOCAL_RETENTION_DAYS=3
REMOTE_RETENTION_DAYS=10
DATABASES="brookfield_prod splitleague_prod lmslocal_prod nook_prod venuemanager"

DATE=$(date +%Y-%m-%d)
failures=0
first_error=""

fail() {
    echo "ERROR: $*" >&2
    failures=$((failures + 1))
    [ -z "$first_error" ] && first_error="$*"
}

# One bclog row for the dashboard warning. psql reads the SQL from stdin so the
# message goes in as a quoted variable (:'msg'), never pasted into the SQL. A
# failure to log is reported but never changes the backup's own result.
report() {
    if ! sudo -u postgres psql -d brookfield_prod -q -X -v ON_ERROR_STOP=1 -v msg="$1" >/dev/null <<'SQL'
INSERT INTO bclog (workstation, section, log, date, time, created_at)
VALUES ('Scheduler', 'Backup', left(:'msg', 250),
        (now() AT TIME ZONE 'Europe/London')::date,
        to_char(now() AT TIME ZONE 'Europe/London', 'HH24:MI'), now());
SQL
    then
        echo "WARNING: could not write the bclog row" >&2
    fi
}

mkdir -p "$BACKUP_DIR" || { echo "ERROR: cannot create $BACKUP_DIR" >&2; exit 1; }

echo "Starting backup for $DATE..."

for db in $DATABASES; do
    name="${db%_prod}"
    dump="$BACKUP_DIR/${name}_backup_$DATE.dump"

    echo "Backing up $db..."
    if ! sudo -u postgres pg_dump -Fc "$db" > "$dump"; then
        fail "pg_dump failed for $db"
        rm -f "$dump"
        continue
    fi

    # A failed dump can still leave a file behind -- an empty one is not a backup.
    if [ ! -s "$dump" ]; then
        fail "pg_dump produced an empty file for $db"
        rm -f "$dump"
        continue
    fi

    if ! gzip -f "$dump"; then
        fail "gzip failed for $db"
        continue
    fi

    echo "Uploading $(basename "$dump.gz")..."
    if ! rclone copy "$dump.gz" "$REMOTE"; then
        fail "upload failed for $db (local copy kept at $dump.gz)"
    fi
done

# venuemanager media (uploaded images and PDFs, /apps/media/venuemanager; see venuemanager docs/MEDIA.md).
# Added 2026-12-18. ONE mirror copy on Drive, not a copy per night: `sync` sends only new or
# changed files. Anything deleted or replaced on the VPS is moved on Drive into a dated
# folder (media-venuemanager-deleted/YYYY-MM-DD) instead of being lost, and those folders are
# purged after REMOTE_RETENTION_DAYS. Pruned by folder NAME, not --min-age: a moved file
# keeps its original upload time, so --min-age would delete it at once.
# To restore: rclone copy bcgoogle:ServerBackups/media-venuemanager /apps/media/venuemanager
MEDIA_DIR="/apps/media/venuemanager"
MEDIA_REMOTE="$REMOTE/media-venuemanager"
MEDIA_DELETED="$REMOTE/media-venuemanager-deleted"
echo "Backing up venuemanager media..."
if [ ! -d "$MEDIA_DIR" ]; then
    # Missing folder = something is wrong; syncing it would empty the Drive copy.
    fail "venuemanager media folder missing: $MEDIA_DIR (Drive copy left untouched)"
elif ! timeout 1800 rclone sync "$MEDIA_DIR" "$MEDIA_REMOTE" --backup-dir "$MEDIA_DELETED/$DATE"; then
    fail "venuemanager media sync to Drive failed"
else
    cutoff=$(date -d "-$REMOTE_RETENTION_DAYS days" +%Y-%m-%d)
    for d in $(rclone lsf --dirs-only "$MEDIA_DELETED" 2>/dev/null); do
        d="${d%/}"
        [[ "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || continue
        if [[ "$d" < "$cutoff" ]]; then
            rclone purge "$MEDIA_DELETED/$d" || fail "could not prune $MEDIA_DELETED/$d"
        fi
    done
fi

# Server secrets (.env files, Drive and GitHub logins), encrypted to a key the owner holds
# off this server; uploads only when something changed. The script and its notes live in
# /root/server-rebuild (the private rebuild guide, not in git). Added 2026-12-09.
SECRETS_BACKUP=/root/server-rebuild/secrets-backup.sh
echo "Backing up server secrets (encrypted)..."
if [ -x "$SECRETS_BACKUP" ]; then
    "$SECRETS_BACKUP" || fail "secrets backup failed"
else
    fail "secrets backup script missing: $SECRETS_BACKUP"
fi

# The rebuild guide's copy of the server's config (no secrets), synced to Drive
# ServerBackups/server-rebuild. timeout: a stuck Drive call must not hold up the night.
SNAPSHOT=/root/server-rebuild/snapshot.sh
echo "Refreshing the server config snapshot..."
if [ -f "$SNAPSHOT" ]; then
    timeout 900 bash "$SNAPSHOT" >/dev/null || fail "server config snapshot failed"
else
    fail "server config snapshot script missing: $SNAPSHOT"
fi

echo "Pruning local backups older than $LOCAL_RETENTION_DAYS days..."
find "$BACKUP_DIR" -name "*backup_*.dump.gz" -mtime +"$LOCAL_RETENTION_DAYS" -delete \
    || fail "local prune failed"

# --include keeps this to our own dump files: ServerBackups holds other things
# (an old database/Archive/*.sql copy) that must not be swept up.
echo "Pruning Drive backups older than $REMOTE_RETENTION_DAYS days..."
rclone delete "$REMOTE" --min-age "${REMOTE_RETENTION_DAYS}d" --include "*backup_*.dump.gz" \
    || fail "Drive prune failed"

if [ "$failures" -gt 0 ]; then
    echo "BACKUP FAILED: $failures error(s) above. Backup for $DATE is NOT safe." >&2
    report "FAILED: $failures error(s) - $first_error"
    exit 1
fi

report "OK: $DATABASES dumped and uploaded to Drive; venuemanager media synced; secrets + server snapshot checked"

echo "Backup complete for $DATE."
echo "  Local: $BACKUP_DIR/*_$DATE.dump.gz ($LOCAL_RETENTION_DAYS days)"
echo "  Drive: $REMOTE ($REMOTE_RETENTION_DAYS days)"
