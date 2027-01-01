#!/usr/bin/env bash
# Orchestrator that runs hyperflare-kit setup steps 01..05 in order.
# Each step script can also be executed standalone.
set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

USER_ARG=""
DISK_DEV="auto"
MOUNT_DIR="/mnt/models"
FLARE_VERSION="${FLARE_VERSION:-v0.8.1}"
FLARE_IMAGE="${FLARE_IMAGE:-}"
SKIP_STORAGE=0
SKIP_GPU_TUNE=0
SKIP_DMA_CHECK=0
NO_START=0

usage() {
  cat <<EOF
Usage: sudo $0 [options]

Options:
  --user USER          Non-root service user (default: \$SUDO_USER)
  --disk DEV           Models block device (default: auto-detect existing mount or LABEL=models, else /dev/sdb1)
  --mount DIR          Models mount point (default: /mnt/models)
  --version VER        Official NVIDIA GitHub release tag or 'latest' (default: v0.8.1)
  --image REF          Extract flare binary from an OCI image instead of official release
  --skip-storage       Skip 02-storage.sh (e.g. disk not attached yet)
  --skip-gpu-tune      Skip 04-install-gpu-tune.sh
  --skip-dma-check     Skip CUDA DMA check in 01-host-tuning.sh
  --no-start           Enable services without starting them immediately
  -h, --help           Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --user) USER_ARG="${2:?missing value for --user}"; shift 2 ;;
    --disk) DISK_DEV="${2:?missing value for --disk}"; shift 2 ;;
    --mount) MOUNT_DIR="${2:?missing value for --mount}"; shift 2 ;;
    --image) FLARE_IMAGE="${2:?missing value for --image}"; FLARE_VERSION=""; shift 2 ;;
    --version) FLARE_VERSION="${2:?missing value for --version}"; FLARE_IMAGE=""; shift 2 ;;
    --skip-storage) SKIP_STORAGE=1; shift ;;
    --skip-gpu-tune) SKIP_GPU_TUNE=1; shift ;;
    --skip-dma-check) SKIP_DMA_CHECK=1; shift ;;
    --no-start) NO_START=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

require_root "$@"
resolve_target_user "${USER_ARG}"

echo "=== Hyperflare System Setup ==="
echo "User: ${TARGET_USER} | Disk: ${DISK_DEV} -> ${MOUNT_DIR} | Flare: ${FLARE_IMAGE:-$FLARE_VERSION}"
echo

STEP01_ARGS=(--user "${TARGET_USER}")
[[ "${SKIP_DMA_CHECK}" -eq 1 ]] && STEP01_ARGS+=(--skip-dma-check)
"${KIT_DIR}/scripts/01-host-tuning.sh" "${STEP01_ARGS[@]}"

if [[ "${SKIP_STORAGE}" -eq 0 ]]; then
  "${KIT_DIR}/scripts/02-storage.sh" --disk "${DISK_DEV}" --mount "${MOUNT_DIR}" --user "${TARGET_USER}"
else
  echo "==> [02-storage] Skipped (--skip-storage)"
fi

if [[ -n "${FLARE_IMAGE}" ]]; then
  "${KIT_DIR}/scripts/03-install-flare.sh" --image "${FLARE_IMAGE}" --mount "${MOUNT_DIR}"
else
  "${KIT_DIR}/scripts/03-install-flare.sh" --version "${FLARE_VERSION}" --mount "${MOUNT_DIR}"
fi

if [[ "${SKIP_GPU_TUNE}" -eq 0 ]]; then
  STEP04_ARGS=()
  [[ "${NO_START}" -eq 1 ]] && STEP04_ARGS+=(--no-start)
  "${KIT_DIR}/scripts/04-install-gpu-tune.sh" "${STEP04_ARGS[@]}"
else
  echo "==> [04-install-gpu-tune] Skipped (--skip-gpu-tune)"
fi

STEP05_ARGS=(--user "${TARGET_USER}")
[[ "${NO_START}" -eq 1 ]] && STEP05_ARGS+=(--no-start)
"${KIT_DIR}/scripts/05-install-hyperflare.sh" "${STEP05_ARGS[@]}"

echo
echo "=== Setup Complete ==="
echo "Configs:"
echo "  /etc/hyperflare/hyperflare.env"
echo "  /etc/default/nvidia-gpu-tune"
echo "Commands:"
echo "  fkit status                  # check profile health, endpoints, GPUs & logs"
echo "  sudo fkit switch             # interactive fzf profile switcher"
echo "  sudo fkit update             # pull latest kit profiles & tools"
echo "  fkit logs -f                 # watch service logs"
