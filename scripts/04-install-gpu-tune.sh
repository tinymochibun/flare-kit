#!/usr/bin/env bash
# Step 4: Install and enable standalone nvidia-gpu-tune.service.
# Can also be run independently on non-Hyperflare GPU VMs.
set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

NO_START=0

usage() {
  cat <<EOF
Usage: sudo $0 [--no-start]

Installs:
  - /usr/local/bin/{nvidia-gpu-tune,gpu-oc}
  - /etc/default/nvidia-gpu-tune (if not already present)
  - /etc/systemd/system/nvidia-gpu-tune.service
Disables legacy nvidia-power-limit.service if present.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-start) NO_START=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

require_root "$@"

echo "==> [04-install-gpu-tune]"

install -m 0755 "${KIT_DIR}/bin/nvidia-gpu-tune" /usr/local/bin/nvidia-gpu-tune
install -m 0755 "${KIT_DIR}/bin/gpu-oc.py"       /usr/local/bin/gpu-oc
install_config_if_missing "${KIT_DIR}/config/nvidia-gpu-tune.env.example" /etc/default/nvidia-gpu-tune

# Disable conflicting legacy service if it exists on this VM
if systemctl list-unit-files nvidia-power-limit.service --no-legend 2>/dev/null | grep -q '^nvidia-power-limit\.service'; then
  echo "Disabling legacy nvidia-power-limit.service (replaced by nvidia-gpu-tune.service)..."
  systemctl disable --now nvidia-power-limit.service 2>/dev/null || true
fi

install -m 0644 "${KIT_DIR}/systemd/nvidia-gpu-tune.service" /etc/systemd/system/nvidia-gpu-tune.service
systemctl daemon-reload
systemctl enable nvidia-gpu-tune.service
echo "Enabled nvidia-gpu-tune.service"

if [[ "${NO_START}" -eq 0 ]]; then
  if [[ -e /dev/nvidia0 ]]; then
    systemctl restart nvidia-gpu-tune.service
    systemctl status nvidia-gpu-tune.service --no-pager || true
  else
    echo "NOTE: /dev/nvidia0 not present (GPUs detached?); service is enabled and will run automatically on boot when GPUs are attached."
  fi
fi
