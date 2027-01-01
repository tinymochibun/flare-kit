#!/usr/bin/env bash
# Step 1: Configure NVIDIA kernel module options (Proxmox/VFIO DMA ordering + ReBAR + P2P)
# and unlimited memlock for the designated Hyperflare user.
# Assumes the NVIDIA driver is already installed.
set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

USER_ARG=""
SKIP_DMA_CHECK=0
NO_RELOAD=0
FORCE_INITRAMFS=0

usage() {
  cat <<EOF
Usage: sudo $0 [--user USER] [--skip-dma-check] [--no-reload] [--force-initramfs]

Configures:
  - /etc/security/limits.d/99-flare.conf (unlimited memlock for USER and root)
  - /etc/modprobe.d/nvidia-flare.conf (RelaxedOrdering=0, ReBAR=1, ForceP2P)
  - update-initramfs -u (when modprobe config changes)
  - Optional CUDA DMA ordering verification if GPUs are currently attached
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --user) USER_ARG="${2:?missing value for --user}"; shift 2 ;;
    --skip-dma-check) SKIP_DMA_CHECK=1; shift ;;
    --no-reload) NO_RELOAD=1; shift ;;
    --force-initramfs) FORCE_INITRAMFS=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

require_root "$@"
resolve_target_user "${USER_ARG}"

echo "==> [01-host-tuning] User=${TARGET_USER}"

if ! command -v nvidia-smi >/dev/null 2>&1 && ! modinfo nvidia >/dev/null 2>&1; then
  echo "ERROR: NVIDIA driver does not appear to be installed (neither nvidia-smi nor nvidia module found)." >&2
  exit 1
fi

# 1. Unlimited memlock (required for Hyperflare Engram staging)
LIMITS_FILE="/etc/security/limits.d/99-flare.conf"
cat <<EOF > "${LIMITS_FILE}"
# Managed by hyperflare-kit (01-host-tuning.sh)
${TARGET_USER} soft memlock unlimited
${TARGET_USER} hard memlock unlimited
root soft memlock unlimited
root hard memlock unlimited
EOF
chmod 0644 "${LIMITS_FILE}"
echo "Wrote ${LIMITS_FILE}"

# 2. NVIDIA modprobe options
# CRITICAL on Proxmox/VFIO: NVreg_EnablePCIERelaxedOrderingMode MUST be 0.
# Enabling Relaxed Ordering lets GPU completion signals overtake D2H DMA writes,
# causing Hyperflare to fail with "invalid or stale device completion record".
MODPROBE_FILE="/etc/modprobe.d/nvidia-flare.conf"
NEW_MODPROBE="$(cat <<'EOF'
# Managed by hyperflare-kit (01-host-tuning.sh)
# Keep NVreg_EnablePCIERelaxedOrderingMode=0 on Proxmox/VFIO (IOMMU enabled).
options nvidia NVreg_EnablePCIERelaxedOrderingMode=0 NVreg_EnableResizableBar=1 NVreg_RegistryDwords="ForceP2P=0x11;RMForceP2PType=1;RMPcieP2PType=2;GrdmaPciTopoCheckOverride=1"
EOF
)"

MODPROBE_CHANGED=0
if [[ ! -f "${MODPROBE_FILE}" ]] || [[ "$(cat "${MODPROBE_FILE}")" != "${NEW_MODPROBE}" ]]; then
  printf '%s\n' "${NEW_MODPROBE}" > "${MODPROBE_FILE}"
  chmod 0644 "${MODPROBE_FILE}"
  MODPROBE_CHANGED=1
  echo "Wrote ${MODPROBE_FILE}"
else
  echo "${MODPROBE_FILE} already up to date."
fi

if [[ "${MODPROBE_CHANGED}" -eq 1 || "${FORCE_INITRAMFS}" -eq 1 ]]; then
  echo "Updating initramfs..."
  update-initramfs -u
fi

# 3. Reload NVIDIA modules if currently loaded with different parameters
if [[ -d /sys/module/nvidia/parameters ]]; then
  CUR_RO="$(cat /sys/module/nvidia/parameters/NVreg_EnablePCIERelaxedOrderingMode 2>/dev/null || echo unknown)"
  CUR_REBAR="$(cat /sys/module/nvidia/parameters/NVreg_EnableResizableBar 2>/dev/null || echo unknown)"
  CUR_DWORDS="$(cat /sys/module/nvidia/parameters/NVreg_RegistryDwords 2>/dev/null || echo '')"
  if [[ "${CUR_RO}" != "0" || "${CUR_REBAR}" != "1" || "${CUR_DWORDS}" != *"ForceP2P=0x11"* ]]; then
    if [[ "${NO_RELOAD}" -eq 1 ]]; then
      echo "NOTE: NVIDIA module parameters differ from ${MODPROBE_FILE}; reboot to apply."
    else
      echo "Reloading NVIDIA kernel modules to apply ${MODPROBE_FILE}..."
      systemctl stop hyperflare.service 2>/dev/null || true
      systemctl stop nvidia-persistenced nvidia-powerd 2>/dev/null || true
      if modprobe -r nvidia_drm nvidia_modeset nvidia_uvm nvidia; then
        modprobe nvidia nvidia_uvm nvidia_modeset nvidia_drm
        echo "NVIDIA modules reloaded cleanly."
      else
        echo "WARNING: Could not unload NVIDIA modules while in use — reboot to apply."
      fi
      systemctl start nvidia-persistenced nvidia-powerd 2>/dev/null || true
    fi
  else
    echo "Active NVIDIA kernel module parameters already match."
  fi
else
  echo "NVIDIA kernel module not currently loaded (GPUs detached?); parameters will apply when GPUs are present."
fi

# 4. Verify CUDA D2H DMA ordering if GPUs are present
if [[ "${SKIP_DMA_CHECK}" -eq 0 ]]; then
  DMA_CHECK="${KIT_DIR}/bin/hyperflare-dma-check.py"
  set +e
  python3 "${DMA_CHECK}"
  rc=$?
  set -e
  if [[ "${rc}" -eq 0 ]]; then
    echo "CUDA DMA ordering check passed."
  elif [[ "${rc}" -eq 2 ]]; then
    echo "NOTE: No GPUs currently attached; skipped DMA ordering check. Run 'hyperflare-dma-check' once GPUs are attached."
  else
    echo "ERROR: CUDA DMA ordering check detected stale reads (exit ${rc}). Reboot or verify NVreg_EnablePCIERelaxedOrderingMode=0." >&2
    exit "${rc}"
  fi
fi
