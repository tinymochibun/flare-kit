#!/usr/bin/env bash
# Shared helper functions for hyperflare-kit scripts.

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export KIT_DIR

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    echo "ERROR: Please run as root (e.g. sudo $0 $*)" >&2
    exit 1
  fi
}

resolve_target_user() {
  local requested="${1:-}"
  if [[ -z "${requested}" ]]; then
    requested="${SUDO_USER:-}"
  fi
  if [[ -z "${requested}" || "${requested}" == "root" ]]; then
    echo "ERROR: Please specify a non-root service user with --user <username>." >&2
    exit 1
  fi
  if ! id -u "${requested}" >/dev/null 2>&1; then
    echo "ERROR: User '${requested}' does not exist on this machine." >&2
    exit 1
  fi
  TARGET_USER="${requested}"
  TARGET_GROUP="$(id -gn "${TARGET_USER}")"
  export TARGET_USER TARGET_GROUP
}

install_config_if_missing() {
  local src="$1"
  local dst="$2"
  local dir
  dir="$(dirname "${dst}")"
  mkdir -p "${dir}"
  if [[ -e "${dst}" ]]; then
    echo "Keeping existing config: ${dst}"
  else
    install -m 0644 "${src}" "${dst}"
    echo "Installed default config: ${dst}"
  fi
}
