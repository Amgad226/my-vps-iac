#!/usr/bin/env bash
# Shared by the deployment runner and the backup CLI. No actions on source.
# Container variables deliberately expand inside sh -c, not on the host.
# shellcheck disable=SC2016

# -------------------------------
# Basic helpers
# -------------------------------
gps_die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

gps_require() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null || gps_die "Missing dependency: $tool"
  done
}

# -------------------------------
# Shared deployment / backup lock
# -------------------------------
gps_runtime_user() {
  GPS_RUNTIME_USER="${SUDO_USER:-${USER:-admin}}"
  if [[ "$GPS_RUNTIME_USER" == root ]]; then
    GPS_RUNTIME_USER="admin"
  fi
  GPS_RUNTIME_HOME=$(getent passwd "$GPS_RUNTIME_USER" | cut -d: -f6)
  [[ -n "$GPS_RUNTIME_HOME" ]] || gps_die "Unknown runtime user: $GPS_RUNTIME_USER"
  GPS_RUNTIME_BACKUP_ROOT="$GPS_RUNTIME_HOME/backups/gps"
}

gps_runtime_lock() {
  gps_require flock
  gps_runtime_user
  mkdir -p "$GPS_RUNTIME_BACKUP_ROOT"
  chmod 700 "$GPS_RUNTIME_BACKUP_ROOT"
  # Never replace/unlink the lock inode: deployment and backup must share it.
  [[ ! -L "$GPS_RUNTIME_BACKUP_ROOT/.operation.lock" ]] || gps_die 'Lock must not be a symlink'
  touch "$GPS_RUNTIME_BACKUP_ROOT/.operation.lock"
  chmod 600 "$GPS_RUNTIME_BACKUP_ROOT/.operation.lock"
  if [[ $EUID == 0 ]]; then
    chown "$GPS_RUNTIME_USER:" "$GPS_RUNTIME_BACKUP_ROOT" "$GPS_RUNTIME_BACKUP_ROOT/.operation.lock"
  fi
  exec {GPS_RUNTIME_LOCK_FD}>"$GPS_RUNTIME_BACKUP_ROOT/.operation.lock"
  flock -w "${LOCK_WAIT_SECONDS:-600}" "$GPS_RUNTIME_LOCK_FD" || gps_die 'GPS deployment/backup lock timed out'
}

# -------------------------------
# PostgreSQL commands on the VPS
# -------------------------------
gps_pg_dump() {
  # Run timeout *inside* the container, so an expired client does not leave a
  # detached pg_dump consuming production resources. Credentials stay inside.
  docker exec "${GPS_POSTGRES_CONTAINER:-gps-postgres}" sh -c '
    exec timeout "$1" pg_dump --no-password -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
      --format=custom --compress="$2" --lock-wait-timeout=30s
  ' sh "${DUMP_TIMEOUT_SECONDS:-3600}" "${COMPRESSION_LEVEL:-3}"
}

gps_pg_query() {
  docker exec "${GPS_POSTGRES_CONTAINER:-gps-postgres}" sh -c '
    exec timeout 30 psql -X -w -U "$POSTGRES_USER" -d "$POSTGRES_DB" -At -v ON_ERROR_STOP=1 -c "$1"
  ' sh "$1"
}

gps_private_file() {
  local file="$1"
  local mode owner
  [[ -f "$file" && ! -L "$file" ]] || gps_die "Missing regular private file: $file"
  mode=$(stat -c '%a' "$file")
  owner=$(stat -c '%u' "$file")
  (( (8#$mode & 077) == 0 )) || gps_die "Use chmod 600 on $file"
  [[ "$owner" == "$EUID" || "$EUID" == 0 ]] || gps_die "File is owned by a different user: $file"
}

# -------------------------------
# Private configuration files
# -------------------------------
gps_load_config() {
  local file="$1"
  local line key value
  gps_private_file "$file"
  # Deliberately not 'source': config is data, never shell commands. Literal
  # KEY=value, optional surrounding quotes, no expansion or inline comments.
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line%$'\r'}
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == *=* ]] || gps_die 'Expected KEY=value in configuration'
    key=${line%%=*}
    value=${line#*=}
    case "$key" in
      R2_ENDPOINT|R2_BUCKET|R2_PREFIX|R2_ACCESS_KEY_ID|R2_SECRET_ACCESS_KEY) ;;
      AGE_RECIPIENT|AGE_IDENTITY_FILE|RETENTION_DAYS|BACKUP_CALENDAR) ;;
      GPS_POSTGRES_CONTAINER|COMPRESSION_LEVEL|DUMP_TIMEOUT_SECONDS) ;;
      TRANSFER_TIMEOUT_SECONDS|RESTORE_TIMEOUT_SECONDS|LOCK_WAIT_SECONDS) ;;
      MIN_FREE_MB|MAX_PENDING_MB|PENDING_RETENTION_DAYS|STALE_AFTER_HOURS) ;;
      SSH_TARGET|REMOTE_BACKUP_SCRIPT|LOCAL_DOCKER_SOCKET|LOCAL_POSTGRES_CONTAINER) ;;
      LOCAL_POSTGRES_PASSWORD|LOCAL_POSTGRES_PORT|LOCAL_POSTGIS_IMAGE) ;;
      *) gps_die "Unknown configuration key: $key" ;;
    esac
    if [[ "$value" == \"*\" || "$value" == \'*\' ]]; then
      value=${value:1:${#value}-2}
    fi
    printf -v "$key" '%s' "$value"
  done < "$file"
}

gps_defaults() {
  R2_PREFIX="${R2_PREFIX:-gps/postgres}"
  RETENTION_DAYS="${RETENTION_DAYS:-14}"
  BACKUP_CALENDAR="${BACKUP_CALENDAR:-*-*-* 03:00:00 Asia/Damascus}"
  GPS_POSTGRES_CONTAINER="${GPS_POSTGRES_CONTAINER:-gps-postgres}"
  COMPRESSION_LEVEL="${COMPRESSION_LEVEL:-3}"
  DUMP_TIMEOUT_SECONDS="${DUMP_TIMEOUT_SECONDS:-3600}"
  TRANSFER_TIMEOUT_SECONDS="${TRANSFER_TIMEOUT_SECONDS:-1800}"
  RESTORE_TIMEOUT_SECONDS="${RESTORE_TIMEOUT_SECONDS:-7200}"
  LOCK_WAIT_SECONDS="${LOCK_WAIT_SECONDS:-600}"
  MIN_FREE_MB="${MIN_FREE_MB:-1024}"
  MAX_PENDING_MB="${MAX_PENDING_MB:-5120}"
  PENDING_RETENTION_DAYS="${PENDING_RETENTION_DAYS:-3}"
  STALE_AFTER_HOURS="${STALE_AFTER_HOURS:-26}"
  LOCAL_DOCKER_SOCKET="${LOCAL_DOCKER_SOCKET:-/var/run/docker.sock}"
  LOCAL_POSTGRES_CONTAINER="${LOCAL_POSTGRES_CONTAINER:-gps-db-local}"
  local key
  for key in RETENTION_DAYS DUMP_TIMEOUT_SECONDS TRANSFER_TIMEOUT_SECONDS \
    RESTORE_TIMEOUT_SECONDS LOCK_WAIT_SECONDS MIN_FREE_MB MAX_PENDING_MB \
    PENDING_RETENTION_DAYS STALE_AFTER_HOURS; do
    [[ ${!key} =~ ^[1-9][0-9]{0,7}$ ]] || gps_die "Invalid positive integer: $key"
  done
  [[ "$COMPRESSION_LEVEL" =~ ^[0-9]$ ]] || gps_die 'COMPRESSION_LEVEL must be 0..9'
  [[ "$R2_PREFIX" =~ ^[a-zA-Z0-9_-]+(/[a-zA-Z0-9_-]+)*$ ]] || gps_die 'Invalid R2_PREFIX'
  [[ "$GPS_POSTGRES_CONTAINER" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || gps_die 'Invalid source container'
}

# -------------------------------
# Cloudflare R2 (S3 API)
# -------------------------------
gps_validate_r2() {
  # Only Cloudflare HTTPS endpoints, including jurisdiction-specific endpoints.
  [[ ${R2_ENDPOINT:-} =~ ^https://[a-f0-9]{32}(\.(eu|us|fedramp))?\.r2\.cloudflarestorage\.com$ ]] || gps_die 'Invalid Cloudflare R2 endpoint'
  [[ ${R2_BUCKET:-} =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || gps_die 'Invalid R2 bucket name'
}

gps_r2() {
  local -a credentials=()
  if [[ -n ${R2_ADMIN_PROFILE:-} ]]; then
    credentials=(--profile "$R2_ADMIN_PROFILE")
  else
    [[ -n ${R2_ACCESS_KEY_ID:-} && -n ${R2_SECRET_ACCESS_KEY:-} ]] || gps_die 'R2 credentials are missing'
  fi
  # Profile credentials override the runtime object-only token for setup only.
  (
    unset AWS_PROFILE AWS_SESSION_TOKEN AWS_SECURITY_TOKEN
    if [[ -n ${R2_ADMIN_PROFILE:-} ]]; then
      unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
    else
      export AWS_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" AWS_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"
    fi
    export AWS_EC2_METADATA_DISABLED=true AWS_PAGER='' AWS_RETRY_MODE=standard AWS_MAX_ATTEMPTS=3
    export AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
    timeout --kill-after=10 "$TRANSFER_TIMEOUT_SECONDS" aws "${credentials[@]}" \
      --endpoint-url "$R2_ENDPOINT" --region auto --cli-connect-timeout 15 --cli-read-timeout 60 "$@"
  )
}

# -------------------------------
# Backup integrity checks
# -------------------------------
gps_valid_id() {
  [[ "$1" =~ ^[0-9]{8}T[0-9]{6}Z-[a-f0-9]{16}$ ]]
}

gps_validate_manifest() {
  jq -e --arg id "$2" '
    .format == 1 and .id == $id and
    (.sha256 | type == "string" and test("^[a-f0-9]{64}$")) and
    (.bytes | type == "number" and . > 0 and . == floor) and
    (.pg_major | type == "number" and . >= 10 and . == floor) and
    (.postgis | type == "string" and test("^[0-9]+[.][0-9]+[.][0-9]+[a-zA-Z0-9_.-]*$")) and
    (.created_at | type == "number" and . > 0 and . == floor)
  ' "$1" >/dev/null || gps_die 'Invalid backup manifest'
}

gps_verify_file() {
  local file="$1"
  local manifest="$2"
  local size hash
  size=$(stat -c %s "$file")
  hash=$(sha256sum "$file")
  hash=${hash%% *}
  [[ "$size" == "$(jq -r .bytes "$manifest")" && "$hash" == "$(jq -r .sha256 "$manifest")" ]] || gps_die 'Backup checksum/size mismatch'
}

# -------------------------------
# Local restore target (never SSH)
# -------------------------------
gps_local_docker() {
  docker --host "unix://$LOCAL_DOCKER_SOCKET" "$@"
}

gps_check_local_target() {
  [[ "$LOCAL_DOCKER_SOCKET" == /* && -S "$LOCAL_DOCKER_SOCKET" ]] || gps_die 'A local Unix Docker socket is required'
  [[ "$LOCAL_POSTGRES_CONTAINER" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ && "$LOCAL_POSTGRES_CONTAINER" != gps-postgres && "$LOCAL_POSTGRES_CONTAINER" != "$GPS_POSTGRES_CONTAINER" ]] || gps_die 'Unsafe local restore container'
  [[ $(gps_local_docker inspect --format '{{index .Config.Labels "cloud.amjad.gps.restore-target"}}' "$LOCAL_POSTGRES_CONTAINER") == local-only ]] || gps_die 'Target is not labelled as a local GPS restore database'
  [[ $(gps_local_docker inspect --format '{{.State.Running}}' "$LOCAL_POSTGRES_CONTAINER") == true ]] || gps_die 'Local database is not running'
}

gps_local_query() {
  gps_local_docker exec "$LOCAL_POSTGRES_CONTAINER" sh -c '
    exec timeout 30 psql -X -w -U "$POSTGRES_USER" -d postgres -At -v ON_ERROR_STOP=1 -c "$1"
  ' sh "$1"
}
