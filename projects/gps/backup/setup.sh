#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=projects/gps/backup/lib.sh
source "$SCRIPT_DIR/lib.sh"

if [[ $# == 1 && $1 == --bash-alias ]]; then
  [[ $EUID != 0 ]] || gps_die 'Run alias setup as the user who will use gps-db'
  [[ -r "$SCRIPT_DIR/gps-db.sh" ]] || gps_die 'Cannot read gps-db.sh in this checkout'
  ALIASES_FILE="$HOME/.bash_aliases"
  printf -v GPS_DB_ALIAS 'alias gps-db=%q' "bash $(printf '%q' "$SCRIPT_DIR/gps-db.sh")"
  if ! grep -Fxq -- "$GPS_DB_ALIAS" "$ALIASES_FILE" 2>/dev/null; then
    printf '\n%s\n' "$GPS_DB_ALIAS" >> "$ALIASES_FILE"
  fi
  printf 'GPS backup alias configured in %s\n' "$ALIASES_FILE"
  exit 0
fi

# shellcheck source=install/backup.sh
source "$SCRIPT_DIR/../../../install/backup.sh"

[[ $# == 0 ]] || gps_die 'Usage: sudo bash projects/gps/backup/setup.sh or bash projects/gps/backup/setup.sh --bash-alias'
[[ $EUID == 0 ]] || gps_die 'Setup needs root to install packages and systemd units'
gps_runtime_user
CONFIG_FILE="$GPS_RUNTIME_HOME/secrets/gps-backup.env"
gps_load_config "$CONFIG_FILE"
gps_defaults
gps_validate_r2
[[ -n ${AGE_RECIPIENT:-} && -n ${R2_ACCESS_KEY_ID:-} && -n ${R2_SECRET_ACCESS_KEY:-} ]] || gps_die 'Set AGE_RECIPIENT and runtime R2 credentials'

# Paths used in systemd units must not contain spaces or systemd specifiers.
for value in "$GPS_RUNTIME_USER" "$GPS_RUNTIME_HOME" "$SCRIPT_DIR" "$CONFIG_FILE"; do
  [[ "$value" =~ ^[a-zA-Z0-9_./-]+$ ]] || gps_die 'Setup paths/user must not contain spaces or systemd specifiers'
done
[[ "$BACKUP_CALENDAR" != *$'\n'* && "$BACKUP_CALENDAR" != *%* && "$BACKUP_CALENDAR" != *\\* ]] || gps_die 'Invalid calendar'
systemd-analyze calendar "$BACKUP_CALENDAR" >/dev/null
install_backup_dependencies
age -r "$AGE_RECIPIENT" </dev/null >/dev/null

# The service and direct SSH runs use the same non-root Docker-capable user.
runuser -u "$GPS_RUNTIME_USER" -- docker info >/dev/null
chown "$GPS_RUNTIME_USER:" "$CONFIG_FILE"
chmod 600 "$CONFIG_FILE"
gps_runtime_lock
install -d -o "$GPS_RUNTIME_USER" -g "$(id -gn "$GPS_RUNTIME_USER")" -m 700 "$GPS_RUNTIME_BACKUP_ROOT/r2"

TEMP_DIR=$(mktemp -d)
trap 'rm -rf -- "$TEMP_DIR"' EXIT

# -------------------------------
# Write the service and daily timer
# -------------------------------
cat > "$TEMP_DIR/gps-db-backup.service" <<EOF
[Unit]
Description=Encrypted GPS PostgreSQL backup to Cloudflare R2
Wants=network-online.target
After=network-online.target docker.service
Requires=docker.service

[Service]
Type=oneshot
User=$GPS_RUNTIME_USER
Environment=USER=$GPS_RUNTIME_USER
Environment=HOME=$GPS_RUNTIME_HOME
ExecStart=/bin/bash $SCRIPT_DIR/gps-db.sh --config $CONFIG_FILE backup
UMask=0077
Nice=10
IOSchedulingClass=best-effort
IOSchedulingPriority=7
NoNewPrivileges=true
PrivateTmp=true
TimeoutStartSec=infinity
StandardOutput=journal
StandardError=journal
EOF

cat > "$TEMP_DIR/gps-db-backup.timer" <<EOF
[Unit]
Description=Daily GPS PostgreSQL backup

[Timer]
OnCalendar=$BACKUP_CALENDAR
Persistent=true
AccuracySec=1min
Unit=gps-db-backup.service

[Install]
WantedBy=timers.target
EOF

# -------------------------------
# Validate, install and enable
# -------------------------------
systemd-analyze verify "$TEMP_DIR/gps-db-backup.service" "$TEMP_DIR/gps-db-backup.timer"
install -m 644 "$TEMP_DIR/gps-db-backup.service" /etc/systemd/system/gps-db-backup.service
install -m 644 "$TEMP_DIR/gps-db-backup.timer" /etc/systemd/system/gps-db-backup.timer
systemctl daemon-reload
systemctl enable gps-db-backup.timer
systemctl restart gps-db-backup.timer
printf 'GPS backup timer installed: %s\n' "$BACKUP_CALENDAR"
printf 'Apply the R2 lifecycle separately with an admin profile; see backup/README.md.\n'
