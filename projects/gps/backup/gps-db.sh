#!/usr/bin/env bash
# Container variables deliberately expand inside sh -c, not on the host.
# shellcheck disable=SC2016
set -Eeuo pipefail
umask 077

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=projects/gps/backup/lib.sh
source "$SCRIPT_DIR/lib.sh"

usage() {
  cat <<'HELP'
Usage: gps-db.sh [--config /absolute/private/file] COMMAND [OPTIONS]
  backup                               Create, encrypt and upload (VPS only)
  retry-upload --backup ID              Retry a retained encrypted file (VPS)
  list                                 List completed backup IDs, oldest first
  status                               Show latest remote backup; fail if stale
  restore (--backup ID | --latest) [--database NEW_NAME]
                                       Restore to a NEW local database
  sync --fresh [--database NEW_NAME]    SSH backup, then restore that exact ID
  lifecycle [--apply --admin-profile PROFILE]
                                       Print policy, or merge/apply it to R2
  check-config                         Validate settings without network access
HELP
}

# -------------------------------
# Read command-line options
# -------------------------------
parse_arguments() {
  CONFIG_FILE=''
  if [[ ${1:-} == --config ]]; then
    [[ $# -ge 3 ]] || gps_die '--config needs a file and command'
    CONFIG_FILE=$2
    shift 2
  fi
  COMMAND=${1:-help}
  if [[ $# -gt 0 ]]; then
    shift
  fi
  case "$COMMAND" in
    help|--help|-h) usage; exit 0 ;;
    backup|retry-upload|list|status|restore|sync|lifecycle|check-config) ;;
    *) usage >&2; exit 2 ;;
  esac

  BACKUP_ID=''
  DATABASE_NAME=''
  LATEST=false
  FRESH=false
  APPLY=false
  R2_ADMIN_PROFILE=''
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --backup|--database|--admin-profile)
        [[ $# -ge 2 && -n $2 ]] || gps_die "Missing value for $1"
        case "$1" in
          --backup)
            [[ -z "$BACKUP_ID" ]] || gps_die 'Duplicate --backup'
            BACKUP_ID=$2 ;;
          --database)
            [[ -z "$DATABASE_NAME" ]] || gps_die 'Duplicate --database'
            DATABASE_NAME=$2 ;;
          --admin-profile) R2_ADMIN_PROFILE=$2 ;;
        esac
        shift 2 ;;
      --latest) LATEST=true; shift ;;
      --fresh) FRESH=true; shift ;;
      --apply) APPLY=true; shift ;;
      *) gps_die "Unknown option: $1" ;;
    esac
  done
  [[ -z "$BACKUP_ID" ]] || gps_valid_id "$BACKUP_ID" || gps_die 'Invalid backup ID'
  [[ -z "$DATABASE_NAME" || "$DATABASE_NAME" =~ ^gps_restore_[a-z0-9_]{1,48}$ ]] || gps_die 'New database name must start with gps_restore_ (max 60 characters)'
  case "$COMMAND" in
    restore) [[ ( -n "$BACKUP_ID" && "$LATEST" == false ) || ( -z "$BACKUP_ID" && "$LATEST" == true ) ]] || gps_die 'Choose --backup ID or --latest' ;;
    retry-upload) [[ -n "$BACKUP_ID" && "$LATEST" == false ]] || gps_die 'retry-upload requires --backup ID' ;;
    *) [[ -z "$BACKUP_ID" && "$LATEST" == false ]] || gps_die 'Backup selector not allowed for this command' ;;
  esac
  [[ "$COMMAND" == restore || "$COMMAND" == sync || -z "$DATABASE_NAME" ]] || gps_die '--database is only for local restore/sync'
  [[ ( "$COMMAND" == sync && "$FRESH" == true ) || ( "$COMMAND" != sync && "$FRESH" == false ) ]] || gps_die 'sync requires --fresh'
  [[ "$COMMAND" == lifecycle || ( "$APPLY" == false && -z "$R2_ADMIN_PROFILE" ) ]] || gps_die 'Lifecycle options not allowed here'
  [[ "$APPLY" == false || -n "$R2_ADMIN_PROFILE" ]] || gps_die 'Applying lifecycle requires a separate --admin-profile'
}

# -------------------------------
# Load configuration and prepare logs
# -------------------------------
load_configuration() {
  gps_require jq timeout sha256sum stat flock
  if [[ -z "$CONFIG_FILE" ]]; then
    case "$COMMAND" in
      backup|retry-upload|check-config)
        gps_runtime_user
        CONFIG_FILE="$GPS_RUNTIME_HOME/secrets/gps-backup.env" ;;
      *) CONFIG_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/gps-backup/client.env" ;;
    esac
  fi
  gps_load_config "$CONFIG_FILE"
  gps_defaults
  gps_validate_r2
  if [[ "$COMMAND" == check-config ]]; then
    [[ -n ${AGE_RECIPIENT:-} && -n ${R2_ACCESS_KEY_ID:-} && -n ${R2_SECRET_ACCESS_KEY:-} ]] || gps_die 'Server encryption recipient and R2 credentials are required'
    printf 'Backup configuration is valid. No network calls made.\n'; exit 0
  fi
}

prepare_state() {
  case "$COMMAND" in
    backup|retry-upload)
      [[ $EUID != 0 ]] || gps_die 'Run backup as the Docker-capable admin user, not root (sudo -u admin)'
      gps_runtime_lock
      STATE_DIR="$GPS_RUNTIME_BACKUP_ROOT/r2" ;;
    *) STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/gps-backup" ;;
  esac
  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_DIR"
  exec {STATE_LOCK_FD}>"$STATE_DIR/.lock"
  flock -w "$LOCK_WAIT_SECONDS" "$STATE_LOCK_FD" || gps_die 'Another backup client operation is still running'
  LOG_FILE="$STATE_DIR/operations.log"
  if [[ -f "$LOG_FILE" ]] && (( $(stat -c %s "$LOG_FILE") > 5242880 )); then
    mv -f "$LOG_FILE" "$LOG_FILE.1"
  fi
  STARTED=$SECONDS
  PHASE=preflight
  WORK_DIR=''
  NEW_DATABASE_CREATED=false
}

# Human-readable stderr; stdout remains reserved for command results.
gps_ui() {
  local color=$1 symbol=$2; shift 2
  if [[ -t 2 && -z ${NO_COLOR:-} && ${TERM:-dumb} != dumb ]]; then
    printf '\033[%sm%s\033[0m %s\n' "$color" "$symbol" "$*" >&2
  else
    printf '%s %s\n' "$symbol" "$*" >&2
  fi
}

gps_size() {
  awk -v n="$1" 'BEGIN {printf "%.1f MiB", n/1048576}'
}

gps_log() {
  local message="$*"
  printf '%s command=%s phase=%s id=%s %s\n' "$(date -u +%FT%TZ)" "$COMMAND" "$PHASE" "${BACKUP_ID:-none}" "$message" >> "$LOG_FILE"
  case "$message" in
    event=start) gps_ui 36 '▶' "Weenha database | $COMMAND | $(date -u +%FT%TZ)" ;;
    event=encrypted*) gps_ui 32 '✓' "Dump encrypted | $(gps_size "${message##*bytes=}")" ;;
    event=uploaded*) gps_ui 32 '✓' "Backup published | $(gps_size "${message##*bytes=}") | $BACKUP_ID" ;;
    event=restored*) gps_ui 32 '✓' "Database restored | ${message#*database=}" ;;
    result=0*) gps_ui 32 '✓' "Completed | $((SECONDS - STARTED))s" ;;
    result=*) gps_ui 31 '✗' "Failed during $PHASE | $message" ;;
    *) gps_ui 36 '•' "$PHASE | $message" ;;
  esac
}

# AWS CLI's native progress is intentionally sent to stderr, including over SSH.
# Keep scheduled jobs quiet; opt in with GPS_BACKUP_PROGRESS=1.
gps_transfer() {
  local direction=$1 bytes=$2 started=$SECONDS; shift 2
  local -a options=(--progress-frequency 1)
  if [[ ${GPS_BACKUP_PROGRESS:-auto} == 0 || ( ${GPS_BACKUP_PROGRESS:-auto} == auto && ! -t 2 ) ]]; then
    options+=(--only-show-errors)
  fi
  gps_log "event=transfer_start direction=$direction bytes=$bytes"
  gps_ui 36 '↕' "$direction | $(gps_size "$bytes")"
  gps_r2 s3 cp "$@" "${options[@]}" >&2
  local elapsed=$((SECONDS - started)) rate
  rate=$(awk -v b="$bytes" -v t="$elapsed" 'BEGIN {if(t>0) printf "%.2f MiB/s",b/1048576/t; else printf "<1s"}')
  gps_log "event=transfer_complete direction=$direction bytes=$bytes duration_seconds=$elapsed"
  gps_ui 32 '✓' "$direction complete | ${elapsed}s | $rate"
}

finish() {
  local result=$?
  trap - EXIT
  if (( result != 0 )) && [[ "$NEW_DATABASE_CREATED" == true ]]; then
    # Only a DB created by this invocation can be dropped, never an existing DB.
    gps_local_docker exec "$LOCAL_POSTGRES_CONTAINER" sh -c 'exec timeout 30 dropdb -w -U "$POSTGRES_USER" "$1"' sh "$DATABASE_NAME" >/dev/null 2>&1 || true
  fi
  [[ -z "$WORK_DIR" ]] || rm -rf -- "$WORK_DIR"
  gps_log "result=$result duration_seconds=$((SECONDS - STARTED))"
  exit "$result"
}
new_work_dir() {
  WORK_DIR=$(mktemp -d "$STATE_DIR/work.XXXXXXXX")
}

check_space() {
  local required_mb=$1 available_kb
  available_kb=$(df -Pk "$STATE_DIR" | awk 'NR == 2 {print $4}')
  (( available_kb >= required_mb * 1024 )) || gps_die "Not enough free space (need ${required_mb} MB)"
}

# -------------------------------
# List completed backups in R2
# -------------------------------
completed_ids() {
  local listing
  listing=$(gps_r2 s3api list-objects-v2 --bucket "$R2_BUCKET" --prefix "$R2_PREFIX/" --output json) || return 1
  jq -r --arg prefix "$R2_PREFIX/" '
    (.Contents // []) | sort_by(.LastModified, .Key) | .[].Key |
    select(startswith($prefix)) | ltrimstr($prefix) |
    select(test("^[0-9]{8}T[0-9]{6}Z-[a-f0-9]{16}\\.json$")) | rtrimstr(".json")
  ' <<< "$listing"
}

get_latest() {
  local ids
  ids=$(completed_ids)
  [[ -n "$ids" ]] || gps_die 'No completed backups found'
  BACKUP_ID=${ids##*$'\n'}
}

fetch_manifest() {
  gps_r2 s3 cp "s3://$R2_BUCKET/$R2_PREFIX/$BACKUP_ID.json" "$WORK_DIR/manifest.json" --only-show-errors
  gps_validate_manifest "$WORK_DIR/manifest.json" "$BACKUP_ID"
}

# -------------------------------
# Upload and publish a complete backup
# -------------------------------
upload_pending() {
  local pending="$STATE_DIR/pending/$BACKUP_ID" remote_head size hash
  [[ -f "$pending.json" && -f "$pending.dump.age" ]] || gps_die 'No complete local encrypted backup with that ID'
  gps_validate_manifest "$pending.json" "$BACKUP_ID"
  gps_verify_file "$pending.dump.age" "$pending.json"
  size=$(jq -r .bytes "$pending.json")
  hash=$(jq -r .sha256 "$pending.json")
  PHASE=upload
  gps_transfer Upload "$size" "$pending.dump.age" "s3://$R2_BUCKET/$R2_PREFIX/$BACKUP_ID.dump.age" \
    --storage-class STANDARD --metadata "sha256=$hash"
  remote_head=$(gps_r2 s3api head-object --bucket "$R2_BUCKET" --key "$R2_PREFIX/$BACKUP_ID.dump.age" --output json)
  jq -e --arg sha "$hash" --argjson bytes "$size" '.ContentLength == $bytes and .Metadata.sha256 == $sha' <<< "$remote_head" >/dev/null || gps_die 'Remote object metadata verification failed'
  gps_log "event=remote_metadata_verified"
  # Commit marker is uploaded last. Readers never choose unfinished uploads.
  gps_r2 s3 cp "$pending.json" "s3://$R2_BUCKET/$R2_PREFIX/$BACKUP_ID.json" --content-type application/json --only-show-errors
  cp "$pending.json" "$STATE_DIR/last-success.json.tmp"
  mv "$STATE_DIR/last-success.json.tmp" "$STATE_DIR/last-success.json"
  rm -- "$pending.dump.age" "$pending.json"
  gps_log "event=uploaded bytes=$size"
  printf '%s\n' "$BACKUP_ID"
}

# -------------------------------
# Create a compressed, encrypted dump
# -------------------------------
create_backup() {
  gps_require docker age
  [[ -n ${AGE_RECIPIENT:-} ]] || gps_die 'AGE_RECIPIENT is required on the VPS'
  # Fail on an invalid encryption key before touching the database.
  age -r "$AGE_RECIPIENT" </dev/null >/dev/null
  mkdir -p "$STATE_DIR/pending"
  # A single partial file may survive SIGKILL; no other writer holds our lock.
  find "$STATE_DIR/pending" -maxdepth 1 -type f -name '*.partial' -delete
  local expired
  while IFS= read -r -d '' expired; do
    gps_log "event=expired_local_pending file=$(basename "$expired")"
    rm -- "$expired"
  done < <(find "$STATE_DIR/pending" -maxdepth 1 -type f -mmin "+$((PENDING_RETENTION_DAYS * 1440))" -print0)
  local used_kb remaining_mb pg_number postgis size hash pending random snapshot_time
  used_kb=$(du -sk "$STATE_DIR/pending" | cut -f1)
  remaining_mb=$((MAX_PENDING_MB - (used_kb + 1023) / 1024))
  (( remaining_mb > 0 )) || gps_die 'Pending upload storage limit reached; retry uploads or increase MAX_PENDING_MB'
  # Reserve room for the maximum permitted dump, not just for an empty file.
  check_space "$((remaining_mb + MIN_FREE_MB))"
  pg_number=$(gps_pg_query "SELECT current_setting('server_version_num')")
  postgis=$(gps_pg_query "SELECT extversion FROM pg_extension WHERE extname='postgis'")
  [[ "$pg_number" =~ ^[0-9]{6}$ && -n "$postgis" ]] || gps_die 'Expected PostgreSQL >= 10 with PostGIS installed'
  random=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
  BACKUP_ID="$(date -u +%Y%m%dT%H%M%SZ)-$random"
  pending="$STATE_DIR/pending/$BACKUP_ID"
  snapshot_time=$(date +%s)
  PHASE=dump
  gps_log "event=creating_encrypted_dump"
  # RLIMIT_FSIZE bounds encrypted disk usage. pipefail catches partial dumps,
  # encryption failure, timeout and quota failure; none can publish a marker.
  if ! (ulimit -f "$((remaining_mb * 1024))"; gps_pg_dump | age -r "$AGE_RECIPIENT" > "$pending.partial"); then
    rm -f -- "$pending.partial"
    gps_die 'Dump/encryption failed; nothing was published'
  fi
  [[ -s "$pending.partial" ]] || gps_die 'Encrypted output is empty'
  mv "$pending.partial" "$pending.dump.age"
  size=$(stat -c %s "$pending.dump.age")
  hash=$(sha256sum "$pending.dump.age")
  hash=${hash%% *}
  jq -n --arg id "$BACKUP_ID" --arg hash "$hash" --arg postgis "$postgis" \
    --argjson bytes "$size" --argjson major "$((pg_number / 10000))" --argjson created "$snapshot_time" \
    '{format:1,id:$id,sha256:$hash,bytes:$bytes,pg_major:$major,postgis:$postgis,created_at:$created}' > "$pending.json"
  gps_log "event=encrypted bytes=$size"
  upload_pending
}

# -------------------------------
# Restore into a NEW local database
# -------------------------------
restore_backup() {
  gps_require docker age
  gps_check_local_target
  gps_log "event=local_target_verified"
  gps_private_file "${AGE_IDENTITY_FILE:?Set AGE_IDENTITY_FILE in client config}"
  new_work_dir
  fetch_manifest
  local pg_number postgis size
  pg_number=$(gps_local_query "SELECT current_setting('server_version_num')")
  postgis=$(gps_local_query "SELECT default_version FROM pg_available_extensions WHERE name='postgis'")
  [[ "$pg_number" =~ ^[0-9]{6}$ ]] || gps_die 'Cannot determine local PostgreSQL version'
  [[ "$((pg_number / 10000))" == "$(jq -r .pg_major "$WORK_DIR/manifest.json")" && "$postgis" == "$(jq -r .postgis "$WORK_DIR/manifest.json")" ]] || gps_die 'Local PostgreSQL major/PostGIS version must match the backup; select a compatible image'
  size=$(jq -r .bytes "$WORK_DIR/manifest.json")
  check_space "$((size * 2 / 1048576 + MIN_FREE_MB + 1))"
  PHASE=download
  gps_transfer Download "$size" "s3://$R2_BUCKET/$R2_PREFIX/$BACKUP_ID.dump.age" "$WORK_DIR/backup.dump.age"
  gps_verify_file "$WORK_DIR/backup.dump.age" "$WORK_DIR/manifest.json"
  gps_log "event=checksum_verified"
  PHASE=decrypt
  gps_log "event=decrypting"
  # Fully verify authenticated decryption BEFORE starting any SQL restore.
  age -d -i "$AGE_IDENTITY_FILE" -o "$WORK_DIR/backup.dump" "$WORK_DIR/backup.dump.age"
  gps_local_docker exec -i "$LOCAL_POSTGRES_CONTAINER" pg_restore --list < "$WORK_DIR/backup.dump" >/dev/null
  [[ -n "$DATABASE_NAME" ]] || DATABASE_NAME="gps_restore_$(date -u +%Y%m%d_%H%M%S)_${BACKUP_ID:17:8}"
  PHASE=restore
  gps_log "event=restoring database=$DATABASE_NAME"
  # createdb fails if the name already exists. Never use --clean/--create on the
  # archive (which could contain the production database name).
  gps_local_docker exec "$LOCAL_POSTGRES_CONTAINER" sh -c 'exec timeout 30 createdb -w -U "$POSTGRES_USER" --template=template0 "$1"' sh "$DATABASE_NAME"
  NEW_DATABASE_CREATED=true
  local diagnostics="$STATE_DIR/last-restore-error.log"
  if ! gps_local_docker exec -i "$LOCAL_POSTGRES_CONTAINER" sh -c '
    exec timeout "$2" pg_restore -w -U "$POSTGRES_USER" -d "$1" \
      --no-owner --no-acl --exit-on-error --single-transaction
  ' sh "$DATABASE_NAME" "$RESTORE_TIMEOUT_SECONDS" < "$WORK_DIR/backup.dump" >"$diagnostics" 2>&1; then
    gps_die "Local restore failed; private diagnostics: $diagnostics"
  fi
  # A successful SQL query also verifies the restored database can be opened.
  gps_local_docker exec "$LOCAL_POSTGRES_CONTAINER" sh -c 'exec timeout 30 psql -X -w -U "$POSTGRES_USER" -d "$1" -At -v ON_ERROR_STOP=1 -c "SELECT postgis_full_version()"' sh "$DATABASE_NAME" >/dev/null
  NEW_DATABASE_CREATED=false
  rm -f -- "$diagnostics"
  gps_log "event=restored database=$DATABASE_NAME"
  printf '%s\n' "$DATABASE_NAME"
}

# -------------------------------
# Configure automatic retention in R2
# -------------------------------
lifecycle() {
  new_work_dir
  jq -n --arg prefix "$R2_PREFIX/" --argjson days "$RETENTION_DAYS" '{Rules:[
    {ID:"gps-postgres-expiration",Status:"Enabled",Filter:{Prefix:$prefix},Expiration:{Days:$days}},
    {ID:"gps-postgres-incomplete-uploads",Status:"Enabled",Filter:{Prefix:$prefix},AbortIncompleteMultipartUpload:{DaysAfterInitiation:1}}
  ]}' > "$WORK_DIR/managed.json"
  if [[ "$APPLY" == false ]]; then cat "$WORK_DIR/managed.json"; return; fi
  PHASE=lifecycle
  if ! gps_r2 s3api get-bucket-lifecycle-configuration --bucket "$R2_BUCKET" --output json > "$WORK_DIR/existing.json" 2> "$WORK_DIR/error"; then
    if [[ $(cat "$WORK_DIR/error") == *NoSuchLifecycleConfiguration* ]]; then
      printf '{"Rules":[]}\n' > "$WORK_DIR/existing.json"
    else
      gps_die 'Could not read existing lifecycle rules; no policy was changed'
    fi
  fi
  jq -s '{Rules:([.[0].Rules[]? | select(.ID != "gps-postgres-expiration" and .ID != "gps-postgres-incomplete-uploads")] + .[1].Rules)}' \
    "$WORK_DIR/existing.json" "$WORK_DIR/managed.json" > "$WORK_DIR/merged.json"
  gps_r2 s3api put-bucket-lifecycle-configuration --bucket "$R2_BUCKET" --lifecycle-configuration "file://$WORK_DIR/merged.json"
  gps_log "event=lifecycle_applied retention_days=$RETENTION_DAYS"
}

# -------------------------------
# Run the selected command
# -------------------------------
parse_arguments "$@"
load_configuration
prepare_state
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
gps_log 'event=start'

[[ "$COMMAND" == lifecycle && "$APPLY" == false ]] || gps_require aws
case "$COMMAND" in
  backup) create_backup ;;
  retry-upload) upload_pending ;;
  list) PHASE=list; completed_ids ;;
  status)
    PHASE=status
    get_latest
    new_work_dir
    fetch_manifest
    age_seconds=$(( $(date +%s) - $(jq -r .created_at "$WORK_DIR/manifest.json") ))
    printf 'latest=%s age_seconds=%s bytes=%s\n' "$BACKUP_ID" "$age_seconds" "$(jq -r .bytes "$WORK_DIR/manifest.json")"
    (( age_seconds >= 0 && age_seconds <= STALE_AFTER_HOURS * 3600 )) || gps_die 'Latest backup is stale or has an invalid timestamp' ;;
  restore)
    [[ "$LATEST" == false ]] || get_latest
    restore_backup ;;
  sync)
    gps_require ssh docker age
    gps_check_local_target
    gps_private_file "${AGE_IDENTITY_FILE:?Set AGE_IDENTITY_FILE}"
    [[ ${SSH_TARGET:-} =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.@-]*$ ]] || gps_die 'Set SSH_TARGET to a host alias from ~/.ssh/config'
    [[ ${REMOTE_BACKUP_SCRIPT:-} =~ ^/[a-zA-Z0-9_./-]+$ && "$REMOTE_BACKUP_SCRIPT" != *..* ]] || gps_die 'REMOTE_BACKUP_SCRIPT must be an absolute path without spaces'
    PHASE=remote_backup
    gps_log "event=requesting_fresh_backup"
    local_progress=0
    if [[ ${GPS_BACKUP_PROGRESS:-auto} == 1 || ( ${GPS_BACKUP_PROGRESS:-auto} == auto && -t 2 ) ]]; then local_progress=1; fi
    # SSH stdout contains ONLY the ID; logs go to stderr. No disabling host key checks.
    BACKUP_ID=$(ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=15 -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
      "$SSH_TARGET" "GPS_BACKUP_PROGRESS=$local_progress bash '$REMOTE_BACKUP_SCRIPT' backup")
    gps_valid_id "$BACKUP_ID" || gps_die 'SSH did not return a single completed backup ID; use list to inspect remote completion'
    restore_backup ;;
  lifecycle) lifecycle ;;
esac