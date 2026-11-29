#!/usr/bin/env bash
# fedora-setup.sh: one-shot BC-250 local-AI setup for Fedora (41 and later).
#
# Applies Readme sections 3.1 to 3.8 on a fresh install:
#   - Vulkan userspace (Mesa RADV) and tools
#   - TTM pages_limit = 16 GiB (modprobe.d, tmpfiles.d and kernel cmdline)
#   - btrfs-safe NVMe swapfile, small zram
#   - tuned throughput-performance (CPU governor)
#   - oberon GPU governor from COPR
#   - Ollama with the Vulkan backend and the tuned override
#   - sleep and suspend turned off
#   - optional: Open WebUI (podman quadlet) and a firewalld rule for your LAN
#
# Not included on purpose: the 40-CU unlock (breaks on every kernel update)
# and the netscan jobs (personal setup of the original author, runs nmap).
#
# Safe to re-run: every step checks before it changes anything.

set -euo pipefail

SWAP_SIZE="16g"
DO_SWAP=1
DO_WEBUI=0
LAN_CIDR=""
HEADLESS=0
WEBUI_PORT=3000
KV_TYPE="q8_0"

usage() {
  cat <<EOF
Usage: sudo $0 [options]

  --webui               Install Open WebUI as a podman service on port ${WEBUI_PORT}
  --lan CIDR            Allow this LAN to reach Open WebUI, e.g. 192.168.1.0/24
  --swap-size SIZE      Swapfile size (default ${SWAP_SIZE})
  --no-swap             Skip the swapfile
  --kv-cache TYPE       Ollama KV cache type: q8_0 (default), q4_0 or f16
  --headless            Boot to text mode (frees about 1 GB; GUI stays installed)
  -h, --help            Show this help

A reboot is needed afterwards for the kernel settings to take effect.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --webui) DO_WEBUI=1 ;;
    --lan) LAN_CIDR="${2:?--lan needs a CIDR}"; shift ;;
    --swap-size) SWAP_SIZE="${2:?--swap-size needs a value}"; shift ;;
    --no-swap) DO_SWAP=0 ;;
    --kv-cache) KV_TYPE="${2:?--kv-cache needs a value}"; shift ;;
    --headless) HEADLESS=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
  shift
done

log()  { printf '\n\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run with sudo."
. /etc/os-release
[[ "${ID:-}" == "fedora" ]] || die "This script targets Fedora (found ${ID:-unknown})."
case "$KV_TYPE" in q8_0|q4_0|f16) ;; *) die "--kv-cache must be q8_0, q4_0 or f16" ;; esac
if [[ -n "$LAN_CIDR" && ! "$LAN_CIDR" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]]; then
  die "--lan must look like 192.168.1.0/24"
fi

if ! grep -qi '0x13fe' /sys/bus/pci/devices/*/device 2>/dev/null; then
  warn "No BC-250 GPU (PCI ID 0x13fe) found. Continuing, but these settings are tuned for that board."
fi

# ---------------------------------------------------------------- packages
log "Installing packages"
PKGS=(mesa-vulkan-drivers vulkan-tools tuned curl pciutils dnf-plugins-core)
(( DO_WEBUI )) && PKGS+=(podman firewalld)
dnf install -y "${PKGS[@]}"

# ---------------------------------------------------------------- TTM / GTT
log "Raising TTM pages_limit to 16 GiB"
PAGES=4194304
echo "options ttm pages_limit=${PAGES} page_pool_size=${PAGES}" > /etc/modprobe.d/ttm-gpu-memory.conf
# tmpfiles runs last at boot, so it must carry the same value (see Readme 3.3)
cat > /etc/tmpfiles.d/gpu-ttm-memory.conf <<EOF
w /sys/module/ttm/parameters/pages_limit - - - - ${PAGES}
w /sys/module/ttm/parameters/page_pool_size - - - - ${PAGES}
EOF
grubby --update-kernel=ALL --remove-args="amdgpu.gttsize" >/dev/null 2>&1 || true
grubby --update-kernel=ALL --args="ttm.pages_limit=${PAGES} ttm.page_pool_size=${PAGES}"
if [[ -w /sys/module/ttm/parameters/pages_limit ]]; then
  echo "$PAGES" > /sys/module/ttm/parameters/pages_limit || true
  echo "$PAGES" > /sys/module/ttm/parameters/page_pool_size || true
fi
dracut -f --regenerate-all

# ---------------------------------------------------------------- zram
log "Capping zram at 2 GiB (it competes with the model for RAM)"
mkdir -p /etc/systemd/zram-generator.conf.d
printf '[zram0]\nzram-size = 2048\n' > /etc/systemd/zram-generator.conf.d/bc250.conf

# ---------------------------------------------------------------- swap
if (( DO_SWAP )); then
  if swapon --show=NAME --noheadings | grep -qvE '^/dev/zram'; then
    log "Disk swap already active, skipping swapfile"
  elif [[ "$(findmnt -no FSTYPE /)" == "btrfs" ]]; then
    log "Creating ${SWAP_SIZE} btrfs swapfile in its own subvolume"
    [[ -d /swap ]] || btrfs subvolume create /swap
    [[ -f /swap/swapfile ]] || btrfs filesystem mkswapfile --size "$SWAP_SIZE" /swap/swapfile
    swapon -p 10 /swap/swapfile
    grep -q '^/swap/swapfile ' /etc/fstab || echo '/swap/swapfile none swap defaults,pri=10 0 0' >> /etc/fstab
  else
    log "Creating ${SWAP_SIZE} swapfile"
    [[ -f /swapfile ]] || { fallocate -l "${SWAP_SIZE^^}" /swapfile; chmod 600 /swapfile; mkswap /swapfile; }
    swapon -p 10 /swapfile
    grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap defaults,pri=10 0 0' >> /etc/fstab
  fi
fi

# ---------------------------------------------------------------- CPU governor
log "Setting tuned profile throughput-performance"
systemctl enable --now tuned
tuned-adm profile throughput-performance

# ---------------------------------------------------------------- GPU governor
log "Installing oberon GPU governor (COPR @exotic-soc/oberon-governor)"
if dnf copr enable -y @exotic-soc/oberon-governor && dnf install -y oberon-governor; then
  systemctl enable --now oberon-governor || warn "oberon-governor service did not start; check: journalctl -u oberon-governor"
else
  warn "Could not install oberon-governor. GPU clocks will be unmanaged until it is installed."
fi

# ---------------------------------------------------------------- Ollama
log "Installing Ollama"
if ! command -v ollama >/dev/null 2>&1; then
  curl -fsSL https://ollama.com/install.sh | sh
else
  echo "Ollama already installed: $(ollama --version 2>/dev/null | head -1)"
fi

mkdir -p /etc/systemd/system/ollama.service.d
cat > /etc/systemd/system/ollama.service.d/override.conf <<EOF
[Service]
Environment="OLLAMA_VULKAN=1"
# Newer Ollama skips integrated GPUs, and the BC-250 reports as one.
# Without this every model runs on the CPU (about 9 tok/s on qwen3:8b).
Environment="OLLAMA_IGPU_ENABLE=1"
Environment="OLLAMA_FLASH_ATTENTION=1"
Environment="OLLAMA_KV_CACHE_TYPE=${KV_TYPE}"
Environment="OLLAMA_CONTEXT_LENGTH=65536"
Environment="OLLAMA_KEEP_ALIVE=30m"
Environment="OLLAMA_MAX_LOADED_MODELS=1"
Environment="OLLAMA_MAX_QUEUE=4"
Environment="OLLAMA_GPU_OVERHEAD=0"
OOMScoreAdjust=-1000
EOF
# GPU device access for the service user (render node)
id ollama >/dev/null 2>&1 && usermod -aG render,video ollama
systemctl daemon-reload
systemctl enable ollama
systemctl restart ollama

log "Checking that Ollama found the GPU"
GPU_OK=0
for _ in $(seq 1 30); do
  LOGS=$(journalctl -u ollama -b --since "-2min" --no-pager 2>/dev/null || true)
  if grep -q 'inference compute.*library=Vulkan' <<<"$LOGS"; then GPU_OK=1; break; fi
  if grep -q 'inference compute.*library=cpu' <<<"$LOGS"; then break; fi
  sleep 2
done
if (( GPU_OK )); then
  echo "Ollama is using the Vulkan GPU."
else
  warn "Ollama did not report a Vulkan GPU. Models will run on the CPU."
  grep -E 'dropping integrated GPU|inference compute' <<<"${LOGS:-}" | tail -3 >&2 || true
  warn "Check: vulkaninfo --summary, and journalctl -u ollama -b | grep -iE 'vulkan|gpu'"
fi

# ---------------------------------------------------------------- Open WebUI
if (( DO_WEBUI )); then
  log "Installing Open WebUI (podman quadlet, port ${WEBUI_PORT})"
  mkdir -p /etc/containers/systemd
  cat > /etc/containers/systemd/open-webui.container <<EOF
[Unit]
Description=Open WebUI
After=ollama.service network-online.target
Wants=ollama.service network-online.target

[Container]
Image=ghcr.io/open-webui/open-webui:main
ContainerName=open-webui
# Host networking lets the container reach Ollama on 127.0.0.1 while
# Ollama itself stays bound to localhost.
Network=host
Volume=open-webui:/app/backend/data
Environment=OLLAMA_BASE_URL=http://127.0.0.1:11434
Environment=PORT=${WEBUI_PORT}
AutoUpdate=registry

[Service]
Restart=always
TimeoutStartSec=900

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl start open-webui.service || warn "Open WebUI did not start yet; check: journalctl -u open-webui"
  systemctl enable --now podman-auto-update.timer || true

  systemctl enable --now firewalld
  if [[ -n "$LAN_CIDR" ]]; then
    RULE="rule family=ipv4 source address=${LAN_CIDR} port port=${WEBUI_PORT} protocol=tcp accept"
    firewall-cmd --permanent --query-rich-rule="$RULE" >/dev/null 2>&1 || firewall-cmd --permanent --add-rich-rule="$RULE"
    firewall-cmd --reload
    echo "Open WebUI reachable from ${LAN_CIDR} on port ${WEBUI_PORT}."
  else
    warn "No --lan given: no firewall rule added. Open WebUI is only guaranteed reachable from this machine."
  fi
  echo "Note: the Fedora Workstation firewall zone already allows ports 1025-65535; Server does not."
fi

# ---------------------------------------------------------------- no sleep
log "Turning off sleep and suspend (this board is a server)"
# Masking the targets blocks suspend from any source: GNOME, logind, the power button.
systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target
# Stop GNOME from trying to suspend when idle, for every user and the login screen.
if command -v dconf >/dev/null 2>&1; then
  for db in local gdm; do
    mkdir -p "/etc/dconf/db/${db}.d"
    cat > "/etc/dconf/db/${db}.d/00-bc250-no-suspend" <<EOF
[org/gnome/settings-daemon/plugins/power]
sleep-inactive-ac-type='nothing'
sleep-inactive-battery-type='nothing'
EOF
  done
  [[ -f /etc/dconf/profile/user ]] || printf 'user-db:user\nsystem-db:local\n' > /etc/dconf/profile/user
  dconf update || true
fi

# ---------------------------------------------------------------- headless
if (( HEADLESS )); then
  log "Setting default boot target to text mode"
  systemctl set-default multi-user.target
fi

# ---------------------------------------------------------------- summary
log "Done. Reboot now, then verify:"
cat <<EOF
  cat /sys/module/ttm/parameters/pages_limit        # 4194304
  cat /sys/class/drm/card*/device/mem_info_gtt_total # about 17179869184
  vulkaninfo --summary | grep -i deviceName          # AMD BC-250 (RADV GFX1013)
  tuned-adm active                                    # throughput-performance
  systemctl is-active ollama oberon-governor
  systemctl is-enabled sleep.target                   # masked
  swapon --show
  ollama run qwen3:8b "hello" && ollama ps             # PROCESSOR must say 100% GPU, not CPU
EOF
(( DO_WEBUI )) && echo "  Open WebUI: http://<board-ip>:${WEBUI_PORT}  (first account created becomes admin)"
exit 0
