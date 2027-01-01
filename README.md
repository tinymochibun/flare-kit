# `flare-kit` (`DeepSeek-V4.1-Flash` on Proxmox / VFIO)

Portable, modular, system-level setup for **NVIDIA Hyperflare** and standalone **NVIDIA GPU tuning** on Debian 13 / Ubuntu 24.04+ VMs (assumes NVIDIA driver is already installed).

Nothing is installed into `/home/*`: all binaries live in `/usr/local/bin`, machine-specific knobs live in `/etc`, services run via `systemd`, and logs go to `journald`.

> **Hardware defaults:** The bundled profile (`gb202-tp2`) and `/etc/default/nvidia-gpu-tune` defaults (`POWER_LIMIT_W=300`, `MEM_OC_MHZ=6000`) are tuned for **2× NVIDIA RTX PRO 6000 Blackwell** (`96 GiB` each). If you are on different GPUs, edit `config/nvidia-gpu-tune.env.example` (or `/etc/default/nvidia-gpu-tune` before enabling `nvidia-gpu-tune.service`) and pick an appropriate deployment/profile for your hardware.

## Quick Start on a Fresh VM

```bash
# Fresh VM with GPUs + models disk attached (auto-detects LABEL=models or existing /mnt/models mount; reboot once so modprobe + memlock take effect)
sudo ./scripts/install.sh --user <username> --no-start
sudo reboot

# After reboot, review & approve the model publisher's signing key interactively (no auto-trust), then start:
sudo fkit trust
sudo systemctl start hyperflare

# Or specify the models disk explicitly:
sudo ./scripts/install.sh --user <username> --disk /dev/sdc1 --no-start

# If GPUs or the models disk aren't attached yet, install everything without starting:
sudo ./scripts/install.sh --user <username> --skip-storage --skip-dma-check --no-start
```

If `/mnt/models` already has the core cached and trusted in `trust.toml`, `hyperflare.service` auto-starts on boot in ~20s with zero re-download.

Or run any step individually:

| Script | Responsibility |
|---|---|
| `scripts/01-host-tuning.sh` | Sets `/etc/modprobe.d/nvidia-flare.conf` (`RelaxedOrdering=0`, `ReBAR=1`, `ForceP2P`), unlimited `memlock`, `update-initramfs -u`, and CUDA DMA check |
| `scripts/02-storage.sh` | Auto-detects & mounts models disk with a safe `nofail` `/etc/fstab` entry, installs UUID-based `99-models-disk.rules` (`rotational=0`), sets ownership on `/mnt/models/hyperflare` |
| `scripts/03-install-flare.sh` | Installs official NVIDIA `/usr/local/bin/flare` (`v0.8.1`, or `--version latest` / `--image REF`), `hyperflare-update`, helper commands, and default `/etc` config templates |
| `scripts/04-install-gpu-tune.sh` | Installs standalone `nvidia-gpu-tune.service` (persistence mode + power limit + NVML OC) and disables legacy `nvidia-power-limit.service` |
| `scripts/05-install-hyperflare.sh` | Renders `User`/`Group` into `hyperflare.service` and enables it |
| `scripts/06-upgrade.sh` | Upgrades an existing VM in place (binary, launcher, env, core), with `--rollback` support |

## Installed System Layout

- **Commands:** `/usr/local/bin/flare`, `/usr/local/bin/fkit` *(symlinked as `flare-kit`)*, `/usr/local/bin/hyperflare-run`, `/usr/local/bin/hyperflare-switch`, `/usr/local/bin/hyperflare-update`, `/usr/local/bin/hyperflare-fetch-binary`, `/usr/local/bin/nvidia-gpu-tune`, `/usr/local/bin/gpu-oc`, `/usr/local/bin/hyperflare-dma-check`, `/usr/local/bin/hyperflare-bench`
- **Configs:**
  - `/etc/hyperflare/hyperflare.env` — active model, GPUs, VRAM/RAM pools, port, MTP settings
  - `/etc/hyperflare/models.d/*.env` — saved model profiles for `fkit switch`
  - `/etc/default/nvidia-gpu-tune` — persistence mode, power limit (`300W`), clock offsets (`+6000 MHz` mem)
- **Systemd & udev:**
  - `/etc/systemd/system/nvidia-gpu-tune.service`
  - `/etc/systemd/system/hyperflare.service`
  - `/etc/udev/rules.d/99-models-disk.rules`

## Behavior When Detaching Disk or GPUs in Proxmox

- **VM always boots cleanly:** `/etc/fstab` uses `defaults,noatime,nofail,x-systemd.device-timeout=5s 0 0`. If the models disk is detached, boot proceeds after at most 5s instead of dropping into emergency mode.
- **`nvidia-gpu-tune.service`:** Uses `ConditionPathExists=/dev/nvidia0`, so it skips cleanly when GPUs are detached and auto-detects the actual GPU count when attached.
- **`hyperflare.service`:** `hyperflare-run` verifies `mountpoint -q /mnt/models` and GPU availability **before** creating any directories. If either is missing, it logs a clear error to `journald` and exits with code `78` (`RestartPreventExitStatus=78`), leaving `hyperflare.service` cleanly in `failed` state without writing to `/` or entering a restart loop.

## Day-to-Day Operations

```bash
# Watch logs
journalctl -u hyperflare -f
journalctl -u nvidia-gpu-tune -n 30

# Edit per-machine settings & apply
sudo $EDITOR /etc/hyperflare/hyperflare.env
sudo systemctl restart hyperflare

sudo $EDITOR /etc/default/nvidia-gpu-tune
sudo systemctl restart nvidia-gpu-tune

# Diagnostics & benchmark
hyperflare-dma-check
gpu-oc
hyperflare-bench
```

## Day-to-Day Control (`fkit`)

Dedicated models drive sizing (format with `sudo mkfs.ext4 -m 1 -L models /dev/sdX1` to reclaim 4% reserved blocks):
- **Minimum (`500 GiB`):** fits 1× DeepSeek-V4.1-Flash core (`~377 GiB`) + prefix cache + staging; `fkit switch` automatically purges old cores *before* downloading when `< 210 GiB` is free.
- **Recommended (`600 GiB – 1 TB`):** at `>= 600 GiB`, same-family switches reuse ~185–200 GiB of hardlinked Engram blobs before purging the old core (much faster downloads).

```bash
# Check active profile health, trust status, every model endpoint, VRAM/RAM/drive, & auto-show logs on error
fkit status

# Interactively review & trust the active model's publisher signing key (no auto-trust)
sudo fkit trust                 # shows Flare's native signing-key & license prompt, saves trust.toml
fkit trust list                 # list currently trusted publishers & fingerprints
sudo fkit trust revoke <FP>     # revoke a trusted signing key fingerprint

# Pull latest curated profiles & tools from this repo
sudo fkit update                # git pull + sync /etc/hyperflare/models.d/ & /usr/local/bin/
sudo fkit update --all          # also update official flare binary + current core delta

# Open interactive fzf picker over saved profiles (prompts to trust new publishers interactively)
sudo fkit switch

# Quick commands
fkit logs -f                    # stream hyperflare.service journald logs
fkit list                       # list all saved model profiles
sudo fkit switch deepseek-v4.1-flash
```

Every switch deletes old cores + caches from `/mnt/models` to keep the dedicated drive clean, downloads the new core, and restarts `hyperflare.service`.

## Upgrading & One-Command Delta Updates (`06-upgrade.sh` & `hyperflare-update`)

- **First-time upgrade of a machine** (switching model cores or updating to official `flare v0.8.1` + `/usr/local/bin/hyperflare-update`):
  ```bash
  sudo ./scripts/06-upgrade.sh --check                 # plan + post-upgrade argv, changes nothing
  sudo ./scripts/06-upgrade.sh --yes --wait 3600       # upgrade binary + kit + env + core
  sudo ./scripts/06-upgrade.sh --rollback latest       # restore previous env + core + launcher
  ```
- **Ongoing one-command delta updates** (checks official NVIDIA GitHub releases + delta-fetches only changed HF core blobs):
  ```bash
  sudo hyperflare-update --check       # check GHCR binary digest + HF core updates (read-only)
  sudo hyperflare-update               # delta-fetch only changed blobs, restart only if changed, health-check
  sudo hyperflare-update --prune-old   # also remove superseded versions via flare models remove + gc
  ```

Defaults: `DeepSeek-V4.1-Flash-1214-BVT4.1-HYB-E4M3-2.54bpw-QAD-FLARE` @ `gb202`, `gb202-tp2` resident (`8.65M` pure-VRAM KV tokens), official NVIDIA `flare v0.8.1`, disk Engram `32G`/4 workers, prefix `16G`, concurrency `16`.

- **RAM:** resident fits `96–192 GiB` hosts. `--pool-vram 60G --pool-ram 160G` is refused below
  `192 GiB` and is the only way to get the 22.28M-token KV pool.
- **Disk:** requires the packed core size (~`370 GiB` for 1214) plus a `10 GiB` margin; the check
  aborts before touching the service.
- **Rollback:** every run stores env + launcher + the archived refs path under
  `/var/backups/hyperflare/<stamp>/`. `--prune-old` deletes the previous core after a healthy
  start, which downgrades rollback to config-only.
- **Offline control:** `OFFLINE=auto|1|0` in `/etc/hyperflare/hyperflare.env` overrides the
  auto-detection (`0` forces an online fetch, `1` forces the cached core).

## Proxmox / VFIO Notes & Reference Benchmarks

1. **First-request crash (`Error: invalid or stale device completion record`):**
   - `ReBAR=1` and all four `ForceP2P` `RegistryDwords` work cleanly on Proxmox/VFIO.
   - `NVreg_EnablePCIERelaxedOrderingMode=1` causes GPU completion signals to overtake D2H DMA writes under AMD-Vi IOMMU / QEMU virtual root ports (`9/10` stale reads). Keep **`NVreg_EnablePCIERelaxedOrderingMode=0`** (`0/20` stale reads) with `BYPASS_PERFORMANCE_CHECK=1` (`--bypass-performance-check` only skips Flare's Linux PCIe preflight check, not runtime optimizations).
2. **Startup crash (`register Engram staging: Cannot allocate memory (os error 12)`):**
   - Fixed by `/etc/security/limits.d/99-flare.conf` + `LimitMEMLOCK=infinity` in `hyperflare.service`.

| Config (`2× RTX PRO 6000 Blackwell`, PCIe Gen5 ×8) | Short / Coding `C=1` Decode | Prefill / Decode | Concurrent `C=4` / `C=8` Aggregate | Peak Power / Temp |
|---|---:|---:|---:|---:|
| **`1214` `BVT4.1 2.54bpw QAD` Resident + official `flare v0.8.1` (`300 W`, `+6000 MHz` Mem — default)** | **`383.4` avg / `452` peak tok/s** (`46.5 ms` TTFT) | `4,990` / `236.6` *(5K)* | **`549.1`** (`C=4`) / **`775.3 tok/s`** (`C=8`) | **`300 W`** |
| `1214` `2.35bpw v3` Resident + `0.7.4-lil` Elastic VMM (`300 W`, `+6000 MHz` Mem) | `231.5 tok/s` | `15,700` / `193.9` *(12K)* | `386.9 tok/s` (`C=4`) | `309 W` / `46°C` |
