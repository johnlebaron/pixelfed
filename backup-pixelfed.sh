#!/usr/bin/env bash
#
# backup-pixelfed.sh - full cold backup of a docker-compose Pixelfed server.
#
# Produces ONE tar archive containing:
#   - the Pixelfed install directory (code, .env, compose files, mysql-*-data,
#     redis-data, storage/, bootstrap/cache, ...)
#   - the media/storage network mount
#   - pixelfed-backup-meta/: a portable mysqldump, versions, resolved compose
#     config, mount info and RESTORE.md
#
# The stack is stopped while files are archived, so the raw database and redis
# files are consistent. It is started again afterwards unless --leave-stopped
# is given (use that when you are about to upgrade, so nothing is written
# between the backup and the upgrade).
#
# Paths are stored relative to / so the archive restores in place:
#   tar -xpf BACKUP --numeric-owner -C / --exclude=pixelfed-backup-meta
#
# Usage:
#   sudo ./backup-pixelfed.sh [options] OUTPUT
#
#   OUTPUT  a directory (a timestamped file name is generated) or a file name
#           ending in .tar, .tar.gz, .tgz or .tar.zst. Must not be inside the
#           install directory or the media mount.
#
# Options:
#   -d, --app-dir DIR    Pixelfed install dir (default: current directory)
#   -m, --media-dir DIR  media network mount (default: /mnt/pixelfed-storage)
#       --leave-stopped  do not restart the stack after a successful backup
#   -h, --help           show this help

set -Eeuo pipefail
umask 077

APP_DIR="$PWD"
MEDIA_DIR="/mnt/pixelfed-storage"
LEAVE_STOPPED=0
OUTPUT=""

META_NAME="pixelfed-backup-meta"

log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date +%H:%M:%S)" "$*" >&2; exit 1; }
usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }

# ---------------------------------------------------------------- arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        -d|--app-dir)    [[ $# -ge 2 ]] || die "$1 needs a value"; APP_DIR="$2"; shift 2 ;;
        -m|--media-dir)  [[ $# -ge 2 ]] || die "$1 needs a value"; MEDIA_DIR="$2"; shift 2 ;;
        --leave-stopped) LEAVE_STOPPED=1; shift ;;
        -h|--help)       usage; exit 0 ;;
        --)              shift; break ;;
        -*)              die "unknown option: $1 (see --help)" ;;
        *)               [[ -z "$OUTPUT" ]] || die "only one OUTPUT may be given"; OUTPUT="$1"; shift ;;
    esac
done
if [[ $# -gt 0 ]]; then
    [[ -z "$OUTPUT" && $# -eq 1 ]] || die "only one OUTPUT may be given"
    OUTPUT="$1"
fi
[[ -n "$OUTPUT" ]] || { usage; die "OUTPUT is required"; }

# ---------------------------------------------------------------- preflight
[[ $EUID -eq 0 ]] || die "run as root (sudo): database files are owned by the container's mysql user"

for cmd in tar docker sha256sum findmnt mountpoint du df gzip; do
    command -v "$cmd" >/dev/null || die "missing required command: $cmd"
done

[[ -d "$APP_DIR" ]] || die "install dir not found: $APP_DIR"
APP_DIR="$(realpath "$APP_DIR")"
[[ -f "$APP_DIR/docker-compose.yml" || -f "$APP_DIR/compose.yml" || -f "$APP_DIR/compose.yaml" || -f "$APP_DIR/docker-compose.yaml" ]] \
    || die "no compose file in $APP_DIR (use --app-dir)"
[[ -f "$APP_DIR/.env" ]] || die "no .env in $APP_DIR; refusing to make a backup that cannot restore the server"

[[ -d "$MEDIA_DIR" ]] || die "media dir not found: $MEDIA_DIR"
MEDIA_DIR="$(realpath "$MEDIA_DIR")"
# An unmounted share looks like an empty local directory; backing that up
# would silently produce an archive without any media.
mountpoint -q "$MEDIA_DIR" || die "$MEDIA_DIR is not a mount point (is the network share mounted?)"
[[ -n "$(ls -A "$MEDIA_DIR")" ]] || die "$MEDIA_DIR is mounted but empty; refusing to continue"

[[ "$APP_DIR" != / && "$MEDIA_DIR" != / ]] || die "refusing to archive /"
case "$MEDIA_DIR/" in "$APP_DIR/"*) die "media dir is inside the install dir; pass the outer one only" ;; esac
case "$APP_DIR/" in "$MEDIA_DIR/"*) die "install dir is inside the media dir" ;; esac

if command -v zstd >/dev/null; then DEFAULT_EXT="tar.zst"; else DEFAULT_EXT="tar.gz"; fi
if [[ -d "$OUTPUT" || "$OUTPUT" == */ ]]; then
    mkdir -p "$OUTPUT"
    OUTPUT="$(realpath "$OUTPUT")/pixelfed-backup-$(hostname -s)-$(date +%Y%m%d-%H%M%S).$DEFAULT_EXT"
else
    [[ -d "$(dirname "$OUTPUT")" ]] || die "output directory does not exist: $(dirname "$OUTPUT")"
    OUTPUT="$(realpath "$(dirname "$OUTPUT")")/$(basename "$OUTPUT")"
fi
case "$OUTPUT" in
    *.tar)         COMPRESS=() ;;
    *.tar.gz|*.tgz)
        if command -v pigz >/dev/null; then COMPRESS=(--use-compress-program=pigz); else COMPRESS=(--gzip); fi ;;
    *.tar.zst)
        command -v zstd >/dev/null || die "zstd not installed; use .tar.gz"
        COMPRESS=(--use-compress-program="zstd -T0 -3") ;;
    *) die "OUTPUT must end in .tar, .tar.gz, .tgz or .tar.zst" ;;
esac
[[ ! -e "$OUTPUT" ]] || die "$OUTPUT already exists"
OUT_DIR="$(dirname "$OUTPUT")"
case "$OUT_DIR/" in
    "$APP_DIR/"*|"$MEDIA_DIR/"*) die "OUTPUT must not be inside $APP_DIR or $MEDIA_DIR" ;;
esac

if docker compose version >/dev/null 2>&1; then
    COMPOSE=(docker compose)
elif command -v docker-compose >/dev/null && docker-compose version 2>/dev/null | grep -q 'v\?2\.'; then
    COMPOSE=(docker-compose)
else
    die "docker compose v2 not found"
fi
compose() { (cd "$APP_DIR" && "${COMPOSE[@]}" "$@"); }

log "Install dir : $APP_DIR"
log "Media mount : $MEDIA_DIR ($(findmnt -no SOURCE,FSTYPE -T "$MEDIA_DIR" | xargs))"
log "Output      : $OUTPUT"

log "Checking free space (sizing the sources, may take a while on a network share)..."
NEED_KB=$(du -skx "$APP_DIR" "$MEDIA_DIR" | awk '{s+=$1} END {print s}')
FREE_KB=$(df -Pk "$OUT_DIR" | awk 'NR==2 {print $4}')
log "Sources: $((NEED_KB / 1024)) MiB, free at destination: $((FREE_KB / 1024)) MiB"
# Media is mostly already-compressed images/video, so assume no savings.
(( FREE_KB > NEED_KB + 1048576 )) || die "not enough free space in $OUT_DIR (need ~$((NEED_KB / 1024 + 1024)) MiB)"

# ---------------------------------------------------------------- cleanup
STAGE="$(mktemp -d "$OUT_DIR/.pixelfed-backup.XXXXXX")"
META="$STAGE/$META_NAME"
mkdir "$META"
PARTIAL="$OUTPUT.partial"
STOPPED=0
SUCCESS=0

cleanup() {
    local rc=$?
    rm -rf -- "$STAGE"
    if [[ $SUCCESS -ne 1 ]]; then
        rm -f -- "$PARTIAL"
    fi
    if [[ $STOPPED -eq 1 ]]; then
        if [[ $SUCCESS -eq 1 && $LEAVE_STOPPED -eq 1 ]]; then
            log "Leaving the stack stopped (--leave-stopped). Start it with: cd $APP_DIR && ${COMPOSE[*]} up -d"
        else
            [[ $SUCCESS -eq 1 ]] || warn "backup failed; restarting the stack"
            log "Starting services: ${RUNNING[*]}"
            compose start "${RUNNING[@]}" || warn "could not restart the stack, check: cd $APP_DIR && ${COMPOSE[*]} ps"
        fi
    fi
    [[ $SUCCESS -eq 1 ]] || printf '[%s] Backup FAILED (exit %s). No archive was written.\n' "$(date +%H:%M:%S)" "$rc" >&2
}
trap cleanup EXIT
trap 'warn "command failed at line $LINENO: $BASH_COMMAND"' ERR
trap 'exit 130' INT TERM

# ---------------------------------------------------------------- metadata (stack still running)
mapfile -t RUNNING < <(compose ps --status running --services 2>/dev/null)
log "Running services: ${RUNNING[*]:-(none)}"

is_running() { local s; for s in "${RUNNING[@]}"; do [[ "$s" == "$1" ]] && return 0; done; return 1; }

{
    echo "created:      $(date -Is)"
    echo "host:         $(hostname -f 2>/dev/null || hostname)"
    echo "install_dir:  $APP_DIR"
    echo "media_dir:    $MEDIA_DIR"
    echo "media_mount:  $(findmnt -no SOURCE,FSTYPE,OPTIONS -T "$MEDIA_DIR")"
    echo "pixelfed:     $(grep -oP "'version'\s*=>\s*'\K[^']+" "$APP_DIR/config/pixelfed.php" 2>/dev/null || echo unknown)"
    echo "services_running_at_backup: ${RUNNING[*]:-none}"
} > "$META/manifest.txt"

if [[ -d "$APP_DIR/.git" ]]; then
    git_app() { git -c safe.directory="$APP_DIR" -C "$APP_DIR" "$@"; }
    {
        echo "branch: $(git_app rev-parse --abbrev-ref HEAD)"
        echo "commit: $(git_app rev-parse HEAD)"
        echo "describe: $(git_app describe --tags --always 2>/dev/null)"
        echo; echo "## status"; git_app status --short
        echo; echo "## recent commits"; git_app log --oneline -20
    } > "$META/git.txt" 2>&1 || warn "could not record git state"
fi

findmnt -T "$MEDIA_DIR" > "$META/media-mount.txt" 2>&1 || true
grep -F " $MEDIA_DIR " /etc/fstab > "$META/fstab-media.txt" 2>/dev/null || true
compose config > "$META/compose-resolved.yml" 2>&1 || warn "could not record compose config"
compose images > "$META/compose-images.txt" 2>&1 || true

if is_running pixelfed; then
    compose exec -T pixelfed php -v > "$META/php-version.txt" 2>&1 || true
fi

# Portable logical dump: lets you restore into a different MySQL version,
# which the raw mysql-*-data directory cannot do.
if is_running db; then
    compose exec -T db mysql --version > "$META/mysql-version.txt" 2>&1 || true
    log "Waiting for the database to accept connections..."
    for _ in $(seq 60); do
        compose exec -T db sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysqladmin -uroot --silent ping' >/dev/null 2>&1 && break
        sleep 2
    done
    log "Dumping database..."
    compose exec -T db sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysqldump -uroot \
            --single-transaction --quick --routines --triggers --events --hex-blob \
            --set-gtid-purged=OFF --databases "$MYSQL_DATABASE"' \
        | gzip > "$META/database.sql.gz" \
        || die "mysqldump failed (see the mysqldump error above)"
    gzip -dc "$META/database.sql.gz" | tail -n 1 | grep -q 'Dump completed' \
        || die "database dump is incomplete"
    log "Database dump: $(du -h "$META/database.sql.gz" | cut -f1)"
else
    warn "db service is not running: no SQL dump, only the raw data directory will be archived"
    echo "none (db was not running)" > "$META/database.sql.gz.MISSING"
fi

cat > "$META/RESTORE.md" <<EOF
# Restoring this backup

Created $(date -Is) on $(hostname). Install dir: $APP_DIR. Media: $MEDIA_DIR.
Run everything as root. BACKUP is the path to this archive.

1. Make sure the media share is mounted at $MEDIA_DIR (see fstab-media.txt
   and media-mount.txt). Files already on the share that are newer than the
   backup are left in place; empty the share first for an exact restore.

2. Stop the current stack and move the install dir aside (keep it until the
   restore is confirmed):

       cd $APP_DIR && docker compose down
       mv $APP_DIR $APP_DIR.before-restore

3. Extract (paths are relative to /):

       tar -xpf BACKUP --numeric-owner -C / --exclude=$META_NAME

4. Rebuild and start. --pull gets a patched PHP base image instead of the one
   this backup was taken with:

       cd $APP_DIR && docker compose build --pull && docker compose up -d

## Restoring the database from the SQL dump instead

Use this if the raw data directory cannot be used, e.g. the MySQL major
version changed (MySQL cannot downgrade 9 -> 8 data files).

       tar -xpf BACKUP -C /tmp $META_NAME/database.sql.gz
       cd $APP_DIR
       # point the db volume at an EMPTY data dir, then:
       docker compose up -d db
       # wait until "docker compose ps db" is healthy, then:
       gzip -dc /tmp/$META_NAME/database.sql.gz \\
         | docker compose exec -T db sh -c 'MYSQL_PWD="\$MYSQL_ROOT_PASSWORD" exec mysql -uroot'
       docker compose up -d
EOF

# ---------------------------------------------------------------- stop and archive
if [[ ${#RUNNING[@]} -gt 0 ]]; then
    log "Stopping the stack for a consistent copy..."
    STOPPED=1
    compose stop -t 120
fi

log "Writing archive (this can take a long time for the media share)..."
tar --create "${COMPRESS[@]}" --file "$PARTIAL" \
    --numeric-owner \
    -C "$STAGE" "$META_NAME" \
    -C / "${APP_DIR#/}" "${MEDIA_DIR#/}"

log "Verifying archive..."
tar --list "${COMPRESS[@]}" --file "$PARTIAL" > "$STAGE/listing.txt"
grep -qx "${APP_DIR#/}/.env" "$STAGE/listing.txt" || die "verification failed: .env missing from archive"
grep -q  "^${MEDIA_DIR#/}/." "$STAGE/listing.txt" || die "verification failed: no media in archive"
FILES=$(wc -l < "$STAGE/listing.txt")

mv -- "$PARTIAL" "$OUTPUT"
chmod 600 "$OUTPUT"
(cd "$OUT_DIR" && sha256sum "$(basename "$OUTPUT")" > "$(basename "$OUTPUT").sha256")
SUCCESS=1

log "Backup complete: $OUTPUT ($(du -h "$OUTPUT" | cut -f1), $FILES entries)"
log "Checksum: $OUTPUT.sha256"
log "Restore instructions: tar -xOf $OUTPUT $META_NAME/RESTORE.md"
log "Copy the archive off this server before upgrading."
