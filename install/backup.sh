#!/usr/bin/env bash

install_backup_dependencies() {
  local package
  local -a missing=()
  for package in age awscli jq; do
    local binary=$package
    [[ "$package" != awscli ]] || binary=aws
    command -v "$binary" >/dev/null || missing+=("$package")
  done
  command -v flock >/dev/null || missing+=(util-linux)
  command -v timeout >/dev/null || missing+=(coreutils)
  command -v ssh >/dev/null || missing+=(openssh-client)
  if (( ${#missing[@]} )); then
    apt-get update
    apt-get install -y --no-install-recommends "${missing[@]}"
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -Eeuo pipefail
  [[ $EUID == 0 ]] || { echo 'Run with sudo to install dependencies.' >&2; exit 1; }
  install_backup_dependencies
fi
