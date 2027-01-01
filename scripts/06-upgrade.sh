#!/usr/bin/env bash
# Step 6: Upgrade the served Hyperflare core in place (e.g. 1017 -> 1214) and retune its knobs.
# Stops the service, backs up config + core refs, refreshes the launcher, retargets the model,
# then starts and optionally health-checks the new core. Rollback is one flag away.
#
#   sudo ./scripts/06-upgrade.sh --check        # plan + dry-run only, changes nothing
#   sudo ./scripts/06-upgrade.sh                 # interactive upgrade, prompts before writing
#   sudo ./scripts/06-upgrade.sh --yes --wait 3600
#   sudo ./scripts/06-upgrade.sh --rollback latest
set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

ENV_FILE="${HYPERFLARE_ENV_FILE:-/etc/hyperflare/hyperflare.env}"
SERVICE="${HYPERFLARE_SERVICE:-hyperflare}"
LAUNCHER="${LAUNCHER_DST:-/usr/local/bin/hyperflare-run}"
BACKUP_ROOT="${BACKUP_ROOT:-/var/backups/hyperflare}"

# --- target core & runtime (defaults = 1214 BVT4.1 2.54bpw QAD + official flare v0.8.1) ---
FLARE_VERSION="${FLARE_VERSION:-v0.8.1}"
FLARE_IMAGE="${FLARE_IMAGE:-}"
MODEL_REPO="local-inference-lab/DeepSeek-V4.1-Flash-1214-BVT4.1-HYB-E4M3-2.54bpw-QAD-FLARE"
MODEL_REVISION="gb202"
MODEL_FILENAME="model.safetensors"
PUBLISHER_NS="local-inference-lab"
PUBLISHER_KEY="ff28cd31163a25ae8f340b0730e3671c2542f9a30ec01bdbedea793a97f7c37d"
DEPLOYMENT="gb202-tp2"
ENGRAM_CACHE="32G"
ENGRAM_WORKERS="4"
PREFIX_CACHE_MEM="16G"
MAX_CONCURRENCY="16"
POOL_VRAM=""
POOL_RAM=""
PACKAGE_GIB="377"      # packed size of the unified gb202 core (first-time download only)
SPACE_MARGIN_GIB="10"

INSTALL_LAUNCHER=1
UPDATE_BINARY=1
START=1
WAIT_SECS=0
ASSUME_YES=0
CHECK_ONLY=0
PRUNE_OLD=0
ROLLBACK_TO=""

usage() {
  cat <<EOF
Usage: sudo $0 [options]

Target core (defaults: DeepSeek-V4.1-Flash-1214, revision gb202, deployment gb202-tp2):
  --repo OWNER/NAME        Hugging Face core repository
  --revision REV           Core revision/branch (default: gb202)
  --filename FILE          Core filename (default: model.safetensors)
  --publisher-ns NS        Publisher namespace (default: local-inference-lab)
  --publisher-key HEX      Publisher key from <rev>/publisher.json
  --deployment NAME        Serve preset: gb202-tp2 (resident) or gb202-tp2-pool
  --pool-vram SIZE         Pooled offload only; needs >=192 GiB host RAM (blank = resident)
  --pool-ram SIZE          Pooled offload only
  --engram-cache SIZE      Disk Engram row cache (default: 32G)
  --engram-workers N       Engram workers (default: 4)
  --prefix-cache SIZE      Host prefix cache (default: 16G)
  --concurrency N          --max-concurrency (default: 16)
  --version VER            Official NVIDIA GitHub release tag or 'latest' (default: v0.8.1)
  --image REF              OCI image for flare binary instead of official release

Behaviour:
  --check                  Print the plan and dry-run argv; change nothing
  --no-launcher            Do not install this kit's hyperflare-run / hyperflare-update
  --no-binary              Do not update /usr/local/bin/flare from --image
  --no-start               Retarget but leave the service stopped
  --wait SECS              Poll /v1/models after start (0 = don't wait)
  --prune-old              Reclaim superseded versions via flare models remove + gc
  --yes                    Non-interactive (skip the confirmation prompt)
  --rollback [TAG|latest]  Restore a previous config + core refs and restart
  -h, --help               Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) MODEL_REPO="${2:?missing value}"; shift 2 ;;
    --revision) MODEL_REVISION="${2:?missing value}"; shift 2 ;;
    --filename) MODEL_FILENAME="${2:?missing value}"; shift 2 ;;
    --publisher-ns) PUBLISHER_NS="${2:?missing value}"; shift 2 ;;
    --publisher-key) PUBLISHER_KEY="${2:?missing value}"; shift 2 ;;
    --deployment) DEPLOYMENT="${2:?missing value}"; shift 2 ;;
    --pool-vram) POOL_VRAM="${2:?missing value}"; shift 2 ;;
    --pool-ram) POOL_RAM="${2:?missing value}"; shift 2 ;;
    --engram-cache) ENGRAM_CACHE="${2:?missing value}"; shift 2 ;;
    --engram-workers) ENGRAM_WORKERS="${2:?missing value}"; shift 2 ;;
    --prefix-cache) PREFIX_CACHE_MEM="${2:?missing value}"; shift 2 ;;
    --concurrency) MAX_CONCURRENCY="${2:?missing value}"; shift 2 ;;
    --version) FLARE_VERSION="${2:?missing value}"; FLARE_IMAGE=""; shift 2 ;;
    --image) FLARE_IMAGE="${2:?missing value}"; FLARE_VERSION=""; shift 2 ;;
    --check) CHECK_ONLY=1; shift ;;
    --no-launcher) INSTALL_LAUNCHER=0; shift ;;
    --no-binary) UPDATE_BINARY=0; shift ;;
    --no-start) START=0; shift ;;
    --wait) WAIT_SECS="${2:?missing value}"; shift 2 ;;
    --prune-old) PRUNE_OLD=1; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    --rollback)
      if [[ -n "${2:-}" && "${2}" != -* ]]; then
        ROLLBACK_TO="$2"; shift 2
      else
        ROLLBACK_TO="latest"; shift
      fi
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

require_root "$@"

# ---------- env helpers ----------
get_kv() {
  local key="$1" default="${2:-}"
  local val
  val="$(grep -E "^[[:space:]]*${key}=" "${ENV_FILE}" 2>/dev/null | tail -n1 | cut -d= -f2- || true)"
  val="${val%\"}"; val="${val#\"}"; val="${val%\'}"; val="${val#\'}"
  printf '%s' "${val:-$default}"
}

set_kv() {
  local key="$1" value="$2"
  local esc="${value//|/\\|}"
  if grep -qE "^[[:space:]]*${key}=" "${ENV_FILE}"; then
    sed -i -E "s|^[[:space:]]*${key}=.*|${key}=${esc}|" "${ENV_FILE}"
  else
    printf '%s=%s\n' "${key}" "${value}" >> "${ENV_FILE}"
  fi
}

retarget() {
  set_kv FLARE_VERSION "${FLARE_VERSION}"
  set_kv FLARE_IMAGE "${FLARE_IMAGE}"
  set_kv MODEL_REPO "${MODEL_REPO}"
  set_kv MODEL_REVISION "${MODEL_REVISION}"
  set_kv MODEL_FILENAME "${MODEL_FILENAME}"
  set_kv PUBLISHER_NS "${PUBLISHER_NS}"
  set_kv PUBLISHER_KEY "${PUBLISHER_KEY}"
  set_kv DEPLOYMENT "${DEPLOYMENT}"
  set_kv POOL_VRAM "${POOL_VRAM}"
  set_kv POOL_RAM "${POOL_RAM}"
  set_kv ENGRAM_CACHE "${ENGRAM_CACHE}"
  set_kv ENGRAM_WORKERS "${ENGRAM_WORKERS}"
  set_kv PREFIX_CACHE_MEM "${PREFIX_CACHE_MEM}"
  set_kv MAX_CONCURRENCY "${MAX_CONCURRENCY}"
}

core_label() {
  local repo="$1"
  local tag
  tag="$(sed -nE 's/.*-([0-9]{4})-TrellisMX.*/\1/p' <<<"${repo}")"
  if [[ -z "${tag}" ]]; then
    tag="$(sed -nE 's/.*[-_]flash[-_]?([0-9]{4}).*/\1/ip' <<<"${repo}")"
  fi
  printf '%s' "${tag:-$(date +%Y%m%d%H%M%S)}"
}

MOUNT_DIR="$(get_kv MOUNT_DIR /mnt/models)"
MODEL_DIR="$(get_kv MODEL_DIR "${MOUNT_DIR}/hyperflare")"
FLARE_BIN="$(get_kv FLARE_BIN /usr/local/bin/flare)"
PORT="$(get_kv PORT 8000)"
CUR_REPO="$(get_kv MODEL_REPO '')"
CUR_REV="$(get_kv MODEL_REVISION '')"

STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="${BACKUP_ROOT}/${STAMP}"

# ---------- rollback ----------
do_rollback() {
  local want="$1" dir
  if [[ "${want}" == "latest" ]]; then
    dir="$(find "${BACKUP_ROOT}" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort | tail -n1 || true)"
  else
    dir="${BACKUP_ROOT}/${want}"
  fi
  [[ -n "${dir}" && -d "${dir}" ]] || { echo "ERROR: no backup found at ${dir:-$BACKUP_ROOT}" >&2; exit 1; }
  echo "==> [06-upgrade] Rolling back from ${dir}"
  systemctl stop "${SERVICE}" 2>/dev/null || true

  if [[ -f "${dir}/hyperflare.env" ]]; then
    cp -a "${dir}/hyperflare.env" "${ENV_FILE}"
    echo "Restored ${ENV_FILE}"
  fi
  if [[ -f "${dir}/hyperflare-run" ]]; then
    install -m 0755 "${dir}/hyperflare-run" "${LAUNCHER}"
    echo "Restored ${LAUNCHER}"
  fi
  local saved_refs
  saved_refs="$(cat "${dir}/refs-renamed-to" 2>/dev/null || true)"
  if [[ -n "${saved_refs}" && -d "${saved_refs}" ]]; then
    rm -rf "${MODEL_DIR}/cores/refs"
    mv "${saved_refs}" "${MODEL_DIR}/cores/refs"
    echo "Restored core refs from ${saved_refs}"
  fi

  systemctl daemon-reload
  systemctl start "${SERVICE}"
  systemctl status "${SERVICE}" --no-pager || true
  echo "Rollback complete. Prior state: $(cat "${dir}/previous-repo" 2>/dev/null || echo unknown)"
}

if [[ -n "${ROLLBACK_TO}" ]]; then
  do_rollback "${ROLLBACK_TO}"
  exit 0
fi

# ---------- preflight ----------
echo "==> [06-upgrade] ${CUR_REPO:-<unset>} -> ${MODEL_REPO} (${MODEL_REVISION})"

[[ -r "${ENV_FILE}" ]] || { echo "ERROR: ${ENV_FILE} not readable. Run scripts/05-install-hyperflare.sh first." >&2; exit 1; }
[[ -x "${FLARE_BIN}" ]] || { echo "ERROR: ${FLARE_BIN} not found." >&2; exit 1; }
if ! command -v nvidia-smi >/dev/null 2>&1; then
  echo "ERROR: nvidia-smi not found." >&2; exit 1
fi
if ! nvidia-smi --query-gpu=index --format=csv,noheader 2>/dev/null | grep -qE '^[0-9]+$'; then
  echo "ERROR: no NVIDIA GPUs detected (VFIO devices detached?)." >&2; exit 1
fi
if ! mountpoint -q "${MOUNT_DIR}"; then
  echo "ERROR: ${MOUNT_DIR} is not mounted." >&2; exit 1
fi

TARGET_CACHED=0
if [[ -d "${MODEL_DIR}/cores/origins" ]] && grep -qF "${MODEL_REPO}" "${MODEL_DIR}/cores/origins"/* 2>/dev/null; then
  TARGET_CACHED=1
fi

AVAIL_GIB="$(df -Pk "${MOUNT_DIR}" | awk 'NR==2{printf "%d", $4/1048576}')"
NEED_GIB=$(( TARGET_CACHED == 1 ? SPACE_MARGIN_GIB : PACKAGE_GIB + SPACE_MARGIN_GIB ))
if [[ "${AVAIL_GIB}" -lt "${NEED_GIB}" ]]; then
  echo "ERROR: ${MOUNT_DIR} has ${AVAIL_GIB} GiB free; need ~${NEED_GIB} GiB." >&2
  echo "       Grow the disk, or reclaim an unused core with:" >&2
  echo "         flare models --core-cache ${MODEL_DIR}/cores remove <MODEL@VERSION> && flare models --core-cache ${MODEL_DIR}/cores gc" >&2
  exit 1
fi

if [[ "${POOL_VRAM}" != "" && "${POOL_RAM}" == "" ]] || [[ "${POOL_VRAM}" == "" && "${POOL_RAM}" != "" ]]; then
  echo "ERROR: pass --pool-vram and --pool-ram together, or neither (resident)." >&2; exit 1
fi
if [[ "${POOL_RAM}" != "" ]]; then
  RAM_GIB="$(awk '/MemTotal/{printf "%d", $2/1048576}' /proc/meminfo)"
  if [[ "${RAM_GIB}" -lt 192 ]]; then
    echo "ERROR: pooled offload needs >=192 GiB host RAM (this host: ${RAM_GIB} GiB). Use resident (no --pool-*)." >&2
    exit 1
  fi
fi

REPO_CHANGED=0
[[ "${CUR_REPO}" != "${MODEL_REPO}" || "${CUR_REV}" != "${MODEL_REVISION}" ]] && REPO_CHANGED=1

cat <<EOF

Plan
  repo        : ${MODEL_REPO}
  revision    : ${MODEL_REVISION}  (current: ${CUR_REPO:-<unset>} @ ${CUR_REV:-<unset>})
  deployment  : ${DEPLOYMENT}$([[ -n "${POOL_VRAM}" ]] && printf ' (pool %s/ram %s)' "${POOL_VRAM}" "${POOL_RAM}" || printf ' (resident)')
  knobs       : engram ${ENGRAM_CACHE}/${ENGRAM_WORKERS}w, prefix ${PREFIX_CACHE_MEM}, concurrency ${MAX_CONCURRENCY}
  env file    : ${ENV_FILE}
  flare bin   : $([[ ${UPDATE_BINARY} -eq 1 ]] && printf 'sync %s -> %s' "${FLARE_IMAGE:-$FLARE_VERSION}" "${FLARE_BIN}" || printf 'unchanged')
  launcher    : $([[ ${INSTALL_LAUNCHER} -eq 1 ]] && printf 'install %s + hyperflare-update' "${LAUNCHER}" || printf 'unchanged')
  core cache  : $([[ ${TARGET_CACHED} -eq 1 ]] && printf 'target already cached (delta refresh via flare download)' || printf 'fresh fetch (~%s GiB)' "${PACKAGE_GIB}")
  backup      : ${BACKUP_DIR}
  free space  : ${AVAIL_GIB} GiB (need ~${NEED_GIB} GiB)
EOF

if [[ "${CHECK_ONLY}" -eq 1 ]]; then
  DRY_BIN="${LAUNCHER}"
  if [[ "${INSTALL_LAUNCHER}" -eq 1 && -x "${KIT_DIR}/bin/hyperflare-run" ]]; then
    DRY_BIN="${KIT_DIR}/bin/hyperflare-run"   # not installed yet: dry-run the target launcher
  fi
  # Dry-run against a projected copy of the env, so --check shows the POST-upgrade argv.
  TMP_ENV="$(mktemp)"
  cp "${ENV_FILE}" "${TMP_ENV}"
  ENV_FILE_SAVED="${ENV_FILE}"
  ENV_FILE="${TMP_ENV}"
  retarget
  ENV_FILE="${ENV_FILE_SAVED}"

  echo
  echo "==> [06-upgrade] --check: dry-run of the target argv (nothing written, service untouched)"
  echo "    launcher: ${DRY_BIN}"
  CHECK_LINE="$(HYPERFLARE_ENV_FILE="${TMP_ENV}" OFFLINE=0 DRY_RUN=1 "${DRY_BIN}" 2>&1 | tail -n1)"
  rm -f "${TMP_ENV}"
  echo "${CHECK_LINE}" | fold -s -w 160 | sed 's/^/    /'
  if [[ "${CHECK_LINE}" != DRY_RUN:* ]]; then
    echo "ERROR: dry-run failed (see above)." >&2
    exit 1
  fi
  echo "==> [06-upgrade] --check complete."
  exit 0
fi

if [[ "${ASSUME_YES}" -eq 0 ]]; then
  read -r -p "Proceed with upgrade? [y/N] " reply
  [[ "${reply}" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 1; }
fi

# ---------- 1. stop ----------
echo "==> [06-upgrade] Stopping ${SERVICE}"
systemctl stop "${SERVICE}" 2>/dev/null || true

# ---------- 2. backup ----------
mkdir -p "${BACKUP_DIR}"
cp -a "${ENV_FILE}" "${BACKUP_DIR}/hyperflare.env"
[[ -x "${LAUNCHER}" ]] && cp -a "${LAUNCHER}" "${BACKUP_DIR}/hyperflare-run"
printf '%s' "${CUR_REPO:-}" > "${BACKUP_DIR}/previous-repo"
printf '%s' "${CUR_REV:-}" > "${BACKUP_DIR}/previous-revision"
echo "Backed up config + launcher to ${BACKUP_DIR}"

# ---------- 3. launcher & tools + flare binary ----------
if [[ "${INSTALL_LAUNCHER}" -eq 1 ]]; then
  install -m 0755 "${KIT_DIR}/bin/flarectl"                /usr/local/bin/flarectl
  ln -sfn /usr/local/bin/flarectl                          /usr/local/bin/hyperflare-kit
  install -m 0755 "${KIT_DIR}/bin/hyperflare-run"          "${LAUNCHER}"
  install -m 0755 "${KIT_DIR}/bin/hyperflare-fetch-binary" /usr/local/bin/hyperflare-fetch-binary
  install -m 0755 "${KIT_DIR}/bin/hyperflare-update"       /usr/local/bin/hyperflare-update
  install -m 0755 "${KIT_DIR}/bin/hyperflare-switch"       /usr/local/bin/hyperflare-switch
  echo "Installed flarectl, ${LAUNCHER}, hyperflare-fetch-binary, hyperflare-update, hyperflare-switch"
fi

if [[ "${UPDATE_BINARY}" -eq 1 ]]; then
  if [[ -n "${FLARE_IMAGE}" ]]; then
    FETCH_HELPER="/usr/local/bin/hyperflare-fetch-binary"
    [[ -x "${FETCH_HELPER}" ]] || FETCH_HELPER="${KIT_DIR}/bin/hyperflare-fetch-binary"
    "${FETCH_HELPER}" --image "${FLARE_IMAGE}" --dst "${FLARE_BIN}"
  else
    "${KIT_DIR}/scripts/03-install-flare.sh" --version "${FLARE_VERSION}" --mount "${MOUNT_DIR}"
  fi
fi

# ---------- 4. retarget env ----------
retarget
echo "Retargeted ${ENV_FILE}"

# ---------- 5. delta-fetch or prepare core ----------
if [[ "${TARGET_CACHED}" -eq 1 ]]; then
  echo "==> [06-upgrade] Target repo already cached; running delta download via hyperflare-update..."
  /usr/local/bin/hyperflare-update --skip-binary --no-restart
elif [[ "${REPO_CHANGED}" -eq 1 && -d "${MODEL_DIR}/cores/refs" ]]; then
  if [[ -n "$(ls -A "${MODEL_DIR}/cores/refs" 2>/dev/null)" ]]; then
    DEST="${MODEL_DIR}/cores/refs.$(core_label "${CUR_REPO:-unknown}").${STAMP}"
    mv "${MODEL_DIR}/cores/refs" "${DEST}"
    printf '%s' "${DEST}" > "${BACKUP_DIR}/refs-renamed-to"
    echo "Archived core refs -> ${DEST} (next start fetches ${MODEL_REPO})"
  fi
fi

# ---------- 6. dry-run gate ----------
echo "==> [06-upgrade] Dry-run"
DRY_LINE="$(DRY_RUN=1 "${LAUNCHER}" 2>&1 | tail -n1)"
echo "${DRY_LINE}" | fold -s -w 160 | sed 's/^/    /'
if [[ "${DRY_LINE}" != DRY_RUN:* ]]; then
  echo "ERROR: launcher dry-run failed; nothing started." >&2
  echo "       Restore with: sudo $0 --rollback ${STAMP}" >&2
  exit 1
fi

if [[ "${START}" -eq 0 ]]; then
  echo "==> [06-upgrade] --no-start: config retargeted, service left stopped."
  exit 0
fi

# ---------- 7. start ----------
echo "==> [06-upgrade] Starting ${SERVICE} (first boot of a new core downloads ~${PACKAGE_GIB} GiB)"
systemctl start "${SERVICE}"

if [[ "${WAIT_SECS}" -gt 0 ]]; then
  echo "==> [06-upgrade] Waiting up to ${WAIT_SECS}s for http://127.0.0.1:${PORT}/v1/models"
  deadline=$((SECONDS + WAIT_SECS))
  healthy=0
  while (( SECONDS < deadline )); do
    if ! systemctl is-active --quiet "${SERVICE}"; then
      echo "ERROR: ${SERVICE} is not active." >&2
      break
    fi
    if curl -fsS --max-time 5 "http://127.0.0.1:${PORT}/v1/models" >/dev/null 2>&1; then
      healthy=1
      break
    fi
    sleep 10
  done
  if [[ "${healthy}" -eq 1 ]]; then
    echo "==> [06-upgrade] Healthy: $(curl -fsS --max-time 5 "http://127.0.0.1:${PORT}/v1/models" | tr -d '\n' | cut -c1-200)"
  else
    echo "ERROR: no healthy endpoint within ${WAIT_SECS}s." >&2
    journalctl -u "${SERVICE}" -n 40 --no-pager >&2 || true
    echo "Roll back with: sudo $0 --rollback ${STAMP}" >&2
    exit 1
  fi
else
  echo "Watch with: journalctl -u ${SERVICE} -f"
fi

# ---------- 8. optional cleanup ----------
if [[ "${PRUNE_OLD}" -eq 1 ]]; then
  saved="$(cat "${BACKUP_DIR}/refs-renamed-to" 2>/dev/null || true)"
  if [[ -n "${saved}" && -d "${saved}" ]]; then
    rm -rf "${saved}"
    echo "Removed previous core refs: ${saved}"
    echo "NOTE: run 'flare models --core-cache ${MODEL_DIR}/cores list' and 'remove'/'gc' to reclaim blobs of different model families."
  fi
else
  if [[ -f "${BACKUP_DIR}/refs-renamed-to" ]]; then
    echo "Previous core refs kept at: $(cat "${BACKUP_DIR}/refs-renamed-to")"
  fi
fi

echo "==> [06-upgrade] Done."
if [[ "${PRUNE_OLD}" -eq 0 ]]; then
  echo "  rollback: sudo $0 --rollback ${STAMP}"
fi
echo "  future updates: sudo hyperflare-update --prune-old"
echo "  bench   : hyperflare-bench --model DeepSeek-V4.1-Flash"
