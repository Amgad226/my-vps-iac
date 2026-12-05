#!/usr/bin/env bash
set -Eeuo pipefail

log() {
  printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"
}

install_backup_dependencies() {
  local -a missing=()
  local package binary

  for package in age jq util-linux coreutils openssh-client curl unzip; do
    case "$package" in
      util-linux) binary=flock ;;
      coreutils) binary=timeout ;;
      openssh-client) binary=ssh ;;
      *) binary="$package" ;;
    esac

    if command -v "$binary" >/dev/null 2>&1; then
      log "[OK] $binary already installed"
    else
      log "[MISSING] $binary"
      missing+=("$package")
    fi
  done

  if (( ${#missing[@]} )); then
    log "Installing missing dependencies..."
    sudo apt-get update
    sudo apt-get install -y --no-install-recommends "${missing[@]}"
  fi

  if command -v aws >/dev/null 2>&1; then
    log "[OK] $(aws --version 2>&1)"
  else
    log "[ERROR] AWS CLI is missing. Install AWS CLI v2."
    return 1
  fi

  log "[SUCCESS] All backup dependencies are ready."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  install_backup_dependencies
fi