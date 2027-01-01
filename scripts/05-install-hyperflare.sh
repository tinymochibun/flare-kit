#!/usr/bin/env bash
# Step 5: Render and enable hyperflare.service for the designated user (logs to journald).
set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

USER_ARG=""
NO_START=0

usage() {
  cat <<EOF
Usage: sudo $0 [--user USER] [--no-start]

Installs /etc/systemd/system/hyperflare.service for USER and enables it.
Logs are written to journald (view with: journalctl -u hyperflare -f).
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --user) USER_ARG="${2:?missing value for --user}"; shift 2 ;;
    --no-start) NO_START=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

require_root "$@"
resolve_target_user "${USER_ARG}"

echo "==> [05-install-hyperflare] User=${TARGET_USER} Group=${TARGET_GROUP}"

if [[ ! -x /usr/local/bin/flare || ! -x /usr/local/bin/hyperflare-run ]]; then
  echo "ERROR: /usr/local/bin/flare or /usr/local/bin/hyperflare-run missing. Run 03-install-flare.sh first." >&2
  exit 1
fi

install_config_if_missing "${KIT_DIR}/config/hyperflare.env.example" /etc/hyperflare/hyperflare.env

# Determine systemd mount unit name from MOUNT_DIR in /etc/hyperflare/hyperflare.env
MOUNT_DIR="$(awk -F= '/^[[:space:]]*MOUNT_DIR=/{print $2; exit}' /etc/hyperflare/hyperflare.env | tr -d '"' | tr -d "'")"
MOUNT_DIR="${MOUNT_DIR:-/mnt/models}"
MOUNT_UNIT="$(systemd-escape -p --suffix=mount "${MOUNT_DIR}")"

SERVICE_DST="/etc/systemd/system/hyperflare.service"
sed \
  -e "s|__HYPERFLARE_USER__|${TARGET_USER}|g" \
  -e "s|__HYPERFLARE_GROUP__|${TARGET_GROUP}|g" \
  -e "s|__MOUNT_UNIT__|${MOUNT_UNIT}|g" \
  "${KIT_DIR}/systemd/hyperflare.service.tmpl" > "${SERVICE_DST}"
chmod 0644 "${SERVICE_DST}"

systemctl daemon-reload
systemctl enable hyperflare.service
echo "Installed and enabled ${SERVICE_DST} (After=${MOUNT_UNIT})"

if [[ "${NO_START}" -eq 0 ]]; then
  if systemctl restart hyperflare.service; then
    sleep 2
    systemctl status hyperflare.service --no-pager || true
  else
    echo "NOTE: hyperflare.service failed to start (expected if ${MOUNT_DIR} or GPUs are currently detached)."
    echo "Inspect details with: journalctl -u hyperflare -n 30 --no-pager"
  fi
fi

echo
echo "Useful commands:"
echo "  journalctl -u hyperflare -f          # watch startup & inference logs"
echo "  sudo systemctl restart hyperflare    # apply edits to /etc/hyperflare/hyperflare.env"
