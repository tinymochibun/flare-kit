#!/usr/bin/env bash
# Step 2: Mount the models disk safely (nofail, 5s timeout, pass=0 so VM still boots if disk is detached),
# install a UUID-based udev rule for rotational=0, and set ownership on /mnt/models/hyperflare.
set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

DISK_DEV="auto"
MOUNT_DIR="/mnt/models"
USER_ARG=""

usage() {
  cat <<EOF
Usage: sudo $0 [--disk auto|/dev/sdX1] [--mount /mnt/models] [--user USER]

Configures:
  - Safe non-blocking /etc/fstab entry (defaults,noatime,nofail,x-systemd.device-timeout=5s 0 0)
  - /etc/udev/rules.d/99-models-disk.rules (sets rotational=0 by filesystem UUID, independent of sdb/sdc naming)
  - Directory structure and ownership under <mount>/hyperflare

When --disk is omitted or 'auto', resolves the current mount at <mount>, else LABEL=models, else /dev/sdb1.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --disk) DISK_DEV="${2:?missing value for --disk}"; shift 2 ;;
    --mount) MOUNT_DIR="${2:?missing value for --mount}"; shift 2 ;;
    --user) USER_ARG="${2:?missing value for --user}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

require_root "$@"
resolve_target_user "${USER_ARG}"

if [[ -z "${DISK_DEV}" || "${DISK_DEV}" == "auto" ]]; then
  if mountpoint -q "${MOUNT_DIR}"; then
    DISK_DEV="$(findmnt -n -o SOURCE "${MOUNT_DIR}" 2>/dev/null || true)"
  fi
  if [[ -z "${DISK_DEV}" || "${DISK_DEV}" == "auto" ]]; then
    DISK_DEV="$(blkid -L models 2>/dev/null || true)"
  fi
  if [[ -z "${DISK_DEV}" || "${DISK_DEV}" == "auto" ]]; then
    DISK_DEV="/dev/sdb1"
  fi
fi

echo "==> [02-storage] Disk=${DISK_DEV} -> ${MOUNT_DIR} | User=${TARGET_USER}"

if [[ ! -b "${DISK_DEV}" ]]; then
  DISK_BASE="$(basename "${DISK_DEV}" | sed -E 's/p?[0-9]+$//')"
  echo "ERROR: Block device ${DISK_DEV} not found." >&2
  echo "If /dev/${DISK_BASE} is brand new and unformatted, partition and format it first:" >&2
  echo "  sudo parted -s /dev/${DISK_BASE} mklabel gpt mkpart primary ext4 0% 100%" >&2
  echo "  sudo mkfs.ext4 -m 1 -L models ${DISK_DEV}" >&2
  exit 1
fi

DISK_UUID="$(blkid -s UUID -o value "${DISK_DEV}" || true)"
FS_TYPE="$(blkid -s TYPE -o value "${DISK_DEV}" || true)"
if [[ -z "${DISK_UUID}" || -z "${FS_TYPE}" ]]; then
  echo "ERROR: ${DISK_DEV} has no filesystem. Format it first (e.g. sudo mkfs.ext4 -L models ${DISK_DEV})." >&2
  exit 1
fi

mkdir -p "${MOUNT_DIR}"
if ! mountpoint -q "${MOUNT_DIR}"; then
  mount "UUID=${DISK_UUID}" "${MOUNT_DIR}"
  echo "Mounted UUID=${DISK_UUID} (${FS_TYPE}) at ${MOUNT_DIR}."
else
  echo "${MOUNT_DIR} is already mounted."
fi

# Update existing fstab entry (if matching UUID or mountpoint) or append a safe nofail entry
FSTAB_LINE="UUID=${DISK_UUID} ${MOUNT_DIR} ${FS_TYPE} defaults,noatime,nofail,x-systemd.device-timeout=5s 0 0"
FSTAB_BAK="/etc/fstab.bak.$(date +%Y%m%d%H%M%S)"
cp -a /etc/fstab "${FSTAB_BAK}"

TMP_FSTAB="$(mktemp)"
trap 'rm -f "${TMP_FSTAB}"' EXIT

awk -v uuid="UUID=${DISK_UUID}" -v mnt="${MOUNT_DIR}" -v newline="${FSTAB_LINE}" '
  BEGIN { replaced = 0 }
  /^[[:space:]]*#/ || /^[[:space:]]*$/ { print; next }
  $1 == uuid || $2 == mnt {
    if (!replaced) {
      print newline
      replaced = 1
    }
    next
  }
  { print }
  END {
    if (!replaced) {
      print newline
    }
  }
' /etc/fstab > "${TMP_FSTAB}"

if ! cmp -s /etc/fstab "${TMP_FSTAB}"; then
  install -m 0644 "${TMP_FSTAB}" /etc/fstab
  echo "Updated /etc/fstab (backup saved to ${FSTAB_BAK}):"
  echo "  ${FSTAB_LINE}"
  systemctl daemon-reload
else
  rm -f "${FSTAB_BAK}"
  echo "/etc/fstab already has the safe nofail entry for ${MOUNT_DIR}."
fi

# UUID-based udev rule for rotational=0 (works even if sdb/sdc shifts across VMs).
# Must sort AFTER 60-persistent-storage.rules so ENV{ID_FS_UUID} is populated!
rm -f /etc/udev/rules.d/60-models-disk.rules
UDEV_RULE="/etc/udev/rules.d/99-models-disk.rules"
cat <<EOF > "${UDEV_RULE}"
# Managed by hyperflare-kit (02-storage.sh)
# Mark the models disk as non-rotational regardless of sdX/vdX/nvme device name.
ACTION=="add|change", SUBSYSTEM=="block", ENV{ID_FS_UUID}=="${DISK_UUID}", RUN+="/bin/sh -c 'for p in /sys%p/queue/rotational /sys%p/../queue/rotational; do [ -w \"\$p\" ] && echo 0 > \"\$p\"; done; true'"
EOF
chmod 0644 "${UDEV_RULE}"
udevadm control --reload-rules || true
echo "Installed ${UDEV_RULE}"

# Apply rotational=0 immediately to parent block device
PARENT_DEV="$(lsblk -no PKNAME "${DISK_DEV}" 2>/dev/null | head -n1 || true)"
if [[ -z "${PARENT_DEV}" ]]; then
  PARENT_DEV="$(basename "${DISK_DEV}")"
fi
if [[ -w "/sys/block/${PARENT_DEV}/queue/rotational" ]]; then
  echo 0 > "/sys/block/${PARENT_DEV}/queue/rotational"
  echo "Set /sys/block/${PARENT_DEV}/queue/rotational = 0"
fi

# Create Hyperflare directory layout & assign ownership to service user
MODEL_DIR="${MOUNT_DIR}/hyperflare"
chmod 0755 "${MOUNT_DIR}"
mkdir -p \
  "${MODEL_DIR}/cores" \
  "${MODEL_DIR}/cache" \
  "${MODEL_DIR}/prefix-cache" \
  "${MODEL_DIR}/.config/flare"
chown -R "${TARGET_USER}:${TARGET_GROUP}" "${MODEL_DIR}"

df -h "${MOUNT_DIR}"
