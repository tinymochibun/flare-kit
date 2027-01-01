#!/usr/bin/env bash
# Step 3: Install Hyperflare binary, system helper tools (/usr/local/bin),
# and default configs (/etc/hyperflare/hyperflare.env, /etc/default/nvidia-gpu-tune).
set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

FLARE_VERSION="${FLARE_VERSION:-v0.8.1}"
FLARE_IMAGE="${FLARE_IMAGE:-}"
USE_STOCK_RELEASE=1
MOUNT_DIR="${MOUNT_DIR:-/mnt/models}"
FORCE_DOWNLOAD=0

usage() {
  cat <<EOF
Usage: sudo $0 [--version v0.8.1|latest] [--image REF] [--mount /mnt/models] [--force]

Installs:
  - /usr/local/bin/flare (default: official NVIDIA GitHub release ${FLARE_VERSION};
                          pass --version latest for newest GitHub release, or --image REF for OCI extraction)
  - /usr/local/bin/{flarectl,hyperflare-kit,hyperflare-run,hyperflare-update,hyperflare-switch,hyperflare-fetch-binary,nvidia-gpu-tune,gpu-oc,hyperflare-dma-check,hyperflare-bench}
  - /etc/hyperflare/hyperflare.env, /etc/hyperflare/kit.conf, and /etc/hyperflare/models.d/*.env
  - /etc/default/nvidia-gpu-tune (if not already present)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --image) FLARE_IMAGE="${2:?missing value for --image}"; USE_STOCK_RELEASE=0; shift 2 ;;
    --stock) USE_STOCK_RELEASE=1; shift ;;
    --version) FLARE_VERSION="${2:?missing value for --version}"; USE_STOCK_RELEASE=1; shift 2 ;;
    --mount) MOUNT_DIR="${2:?missing value for --mount}"; shift 2 ;;
    --force) FORCE_DOWNLOAD=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

require_root "$@"

if [[ -n "${FLARE_IMAGE}" && "${USE_STOCK_RELEASE}" -eq 1 && "${FLARE_VERSION}" == "v0.8.1" ]]; then
  USE_STOCK_RELEASE=0
fi

ARCH="$(uname -m)"
case "${ARCH}" in
  x86_64)  FLARE_ARCH="amd64" ;;
  aarch64) FLARE_ARCH="arm64" ;;
  *) echo "ERROR: Unsupported architecture: ${ARCH}" >&2; exit 1 ;;
esac

FLARE_DST="/usr/local/bin/flare"
DOC_DST="/usr/local/share/doc/hyperflare"

# Install helper scripts & tools first so hyperflare-fetch-binary is available
install -m 0755 "${KIT_DIR}/bin/flarectl"                /usr/local/bin/flarectl
ln -sfn /usr/local/bin/flarectl                          /usr/local/bin/hyperflare-kit
install -m 0755 "${KIT_DIR}/bin/hyperflare-run"          /usr/local/bin/hyperflare-run
install -m 0755 "${KIT_DIR}/bin/hyperflare-update"       /usr/local/bin/hyperflare-update
install -m 0755 "${KIT_DIR}/bin/hyperflare-switch"       /usr/local/bin/hyperflare-switch
install -m 0755 "${KIT_DIR}/bin/hyperflare-fetch-binary" /usr/local/bin/hyperflare-fetch-binary
install -m 0755 "${KIT_DIR}/bin/nvidia-gpu-tune"         /usr/local/bin/nvidia-gpu-tune
install -m 0755 "${KIT_DIR}/bin/gpu-oc.py"               /usr/local/bin/gpu-oc
install -m 0755 "${KIT_DIR}/bin/hyperflare-dma-check.py" /usr/local/bin/hyperflare-dma-check
install -m 0755 "${KIT_DIR}/bin/hyperflare-bench.py"     /usr/local/bin/hyperflare-bench
echo "Installed tools into /usr/local/bin/"

# Install fzf for interactive hyperflare-switch menu if apt-get is available
if ! command -v fzf >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
  echo "Installing fzf for interactive hyperflare-switch menu..."
  apt-get update -qq && apt-get install -y -qq fzf || echo "NOTE: could not install fzf; hyperflare-switch will use built-in select menu."
fi

if [[ "${USE_STOCK_RELEASE}" -eq 0 ]]; then
  echo "==> [03-install-flare] Image=${FLARE_IMAGE}"
  FETCH_ARGS=(--image "${FLARE_IMAGE}" --dst "${FLARE_DST}")
  [[ "${FORCE_DOWNLOAD}" -eq 1 ]] && FETCH_ARGS+=(--force)
  /usr/local/bin/hyperflare-fetch-binary "${FETCH_ARGS[@]}"
else
  if [[ "${FLARE_VERSION}" == "latest" ]]; then
    FLARE_VERSION="$(curl -fsSL https://api.github.com/repos/NVIDIA/hyperflare-inference/releases/latest \
      | python3 -c 'import sys,json; print(json.load(sys.stdin)["tag_name"])')"
  fi
  FLARE_URL="https://github.com/NVIDIA/hyperflare-inference/releases/download/${FLARE_VERSION}/flare-linux-${FLARE_ARCH}.tgz"
  echo "==> [03-install-flare] Official Release=${FLARE_VERSION} (${FLARE_ARCH})"
  NEED_DOWNLOAD=1
  if [[ -x "${FLARE_DST}" && "${FORCE_DOWNLOAD}" -eq 0 ]]; then
    INSTALLED_VER="$("${FLARE_DST}" --version 2>/dev/null || true)"
    VER_NUM="${FLARE_VERSION#v}"
    if [[ "${INSTALLED_VER}" == "flare ${VER_NUM}" ]]; then
      echo "flare already installed at ${FLARE_DST}: ${INSTALLED_VER}"
      NEED_DOWNLOAD=0
    fi
  fi

  if [[ "${NEED_DOWNLOAD}" -eq 1 ]]; then
    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "${TMP_DIR}"' EXIT
    echo "Downloading ${FLARE_URL}..."
    curl -fsSL -o "${TMP_DIR}/flare.tgz" "${FLARE_URL}"
    tar -xzf "${TMP_DIR}/flare.tgz" -C "${TMP_DIR}"
    if [[ ! -f "${TMP_DIR}/flare/flare" ]]; then
      echo "ERROR: Expected flare binary not found in release archive." >&2
      exit 1
    fi
    install -m 0755 "${TMP_DIR}/flare/flare" "${FLARE_DST}"
    mkdir -p "${DOC_DST}"
    for doc in LICENSE NOTICE THIRD_PARTY_NOTICES.md; do
      if [[ -f "${TMP_DIR}/flare/${doc}" ]]; then
        install -m 0644 "${TMP_DIR}/flare/${doc}" "${DOC_DST}/${doc}"
      fi
    done
    echo "Installed ${FLARE_DST}: $("${FLARE_DST}" --version)"
  fi
fi

# Install default configs without overwriting existing machine-specific edits
if [[ -e /etc/hyperflare/hyperflare.env ]]; then
  echo "Keeping existing config: /etc/hyperflare/hyperflare.env"
else
  mkdir -p /etc/hyperflare
  sed \
    -e "s|^MOUNT_DIR=.*|MOUNT_DIR=${MOUNT_DIR}|" \
    -e "s|^MODEL_DIR=.*|MODEL_DIR=${MOUNT_DIR}/hyperflare|" \
    "${KIT_DIR}/config/hyperflare.env.example" > /etc/hyperflare/hyperflare.env
  chmod 0644 /etc/hyperflare/hyperflare.env
  echo "Installed default config: /etc/hyperflare/hyperflare.env (MOUNT_DIR=${MOUNT_DIR})"
fi
install_config_if_missing "${KIT_DIR}/config/nvidia-gpu-tune.env.example" /etc/default/nvidia-gpu-tune

# Record kit checkout path so `sudo hyperflare-kit update` can git pull & sync profiles anytime
mkdir -p /etc/hyperflare
KIT_OWNER="$(stat -c '%U' "${KIT_DIR}" 2>/dev/null || echo root)"
cat <<EOF > /etc/hyperflare/kit.conf
# Managed by hyperflare-kit (03-install-flare.sh)
KIT_DIR="${KIT_DIR}"
KIT_USER="${KIT_OWNER}"
EOF
chmod 0644 /etc/hyperflare/kit.conf

# Install built-in model switcher profiles and record manifest so retired kit profiles are pruned on update
if [[ -d "${KIT_DIR}/config/models.d" ]]; then
  mkdir -p /etc/hyperflare/models.d
  : > /etc/hyperflare/.kit-profiles
  for prof in "${KIT_DIR}/config/models.d"/*.env; do
    [[ -f "${prof}" ]] || continue
    base="$(basename "${prof}")"
    install -m 0644 "${prof}" "/etc/hyperflare/models.d/${base}"
    printf '%s\n' "${base}" >> /etc/hyperflare/.kit-profiles
  done
  chmod 0644 /etc/hyperflare/.kit-profiles
  echo "Synced built-in model profiles to /etc/hyperflare/models.d/"
fi
