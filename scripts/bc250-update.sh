#!/usr/bin/env bash
# bc250-update.sh: back up Open WebUI, update Ollama and Open WebUI, verify.
#
# Made for a board set up by scripts/fedora-setup.sh:
#   - Ollama from ollama.com/install.sh, tuned by
#     drop-ins in /etc/systemd/system/ollama.service.d/ (any file name)
#     (OLLAMA_VULKAN=1 and OLLAMA_IGPU_ENABLE=1 must survive the update)
#   - Open WebUI as the podman quadlet open-webui.service, data in the
#     podman volume "open-webui", port 3000
#
# Each run:
#   1. Backs up the Open WebUI volume (chats, users, settings) and the
#      Ollama drop-ins to /var/backups/bc250, keeping the newest 5.
#   2. Updates Ollama if a newer release exists, then restores the
#      drop-ins if the installer touched them.
#   3. Pulls the newest Open WebUI image and restarts it.
#   4. Checks Ollama runs a model at 100% GPU and Open WebUI answers.
#      If Open WebUI fails, it goes back to the old image and the backup.
#
# Downloaded models are not backed up (they are large and can be pulled again).

set -euo pipefail

BACKUP_DIR="/var/backups/bc250"
KEEP=5
WEBUI_VOLUME="open-webui"
WEBUI_SERVICE="open-webui.service"
WEBUI_IMAGE="ghcr.io/open-webui/open-webui:main"
WEBUI_PORT=3000
DROPIN_DIR="/etc/systemd/system/ollama.service.d"
DROPIN_SAVE="/var/backups/bc250/ollama.service.d"
OLLAMA_API="http://127.0.0.1:11434"
INSTALL_PATH="/usr/local/sbin/bc250-update"
TEST_MODEL=""

DO_OLLAMA=1
DO_WEBUI=1
DO_UPDATE=1
FORCE_OLLAMA=0
ACTION="run"
RESTORE_FILE=""

usage() {
  cat <<EOF
Usage: sudo $0 [options]

  (no options)          Back up, update Ollama and Open WebUI, verify
  --backup-only         Only back up Open WebUI, change nothing else
  --skip-ollama         Do not update Ollama
  --skip-webui          Do not update Open WebUI (still backs it up)
  --force-ollama        Reinstall Ollama even if it is already the latest
  --keep N              Backups to keep (default ${KEEP})
  --model NAME          Model for the GPU check (default: qwen3:8b if
                        installed, else the smallest installed model)
  --list-backups        Show saved backups
  --restore FILE        Put a backup back into Open WebUI (replaces current data)
  --install-timer       Run this weekly (Sunday 04:00) with systemd
  --remove-timer        Remove the weekly run
  -h, --help            Show this help

Backups go to ${BACKUP_DIR}. Logs of timer runs: journalctl -u bc250-update
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --backup-only) DO_UPDATE=0 ;;
    --skip-ollama) DO_OLLAMA=0 ;;
    --skip-webui) DO_WEBUI=0 ;;
    --force-ollama) FORCE_OLLAMA=1 ;;
    --keep) KEEP="${2:?--keep needs a number}"; shift ;;
    --model) TEST_MODEL="${2:?--model needs a name}"; shift ;;
    --list-backups) ACTION="list" ;;
    --restore) ACTION="restore"; RESTORE_FILE="${2:?--restore needs a file}"; shift ;;
    --install-timer) ACTION="install-timer" ;;
    --remove-timer) ACTION="remove-timer" ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
  shift
done

log()  { printf '\n\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run with sudo."
[[ "$KEEP" =~ ^[1-9][0-9]*$ ]] || die "--keep must be a number of 1 or more"

FAILED=0
fail() { warn "$*"; FAILED=1; }

have_webui() {
  command -v podman >/dev/null 2>&1 && podman volume exists "$WEBUI_VOLUME" 2>/dev/null
}

wait_webui() {
  # First start after an update can run database migrations; allow 10 minutes.
  local i
  for i in $(seq 1 120); do
    curl -fsS --max-time 5 "http://127.0.0.1:${WEBUI_PORT}/health" >/dev/null 2>&1 && return 0
    sleep 5
  done
  return 1
}

# ---------------------------------------------------------------- backup
backup_webui() {
  local stamp file
  stamp=$(date +%Y-%m-%d_%H%M%S)
  file="${BACKUP_DIR}/open-webui-${stamp}.tar.gz"
  mkdir -p "$BACKUP_DIR"
  chmod 700 "$BACKUP_DIR"

  log "Backing up Open WebUI chats and settings"
  # Stop the container so the SQLite database is not written mid-copy.
  local was_active=0
  systemctl is-active --quiet "$WEBUI_SERVICE" && was_active=1
  (( was_active )) && systemctl stop "$WEBUI_SERVICE"
  if podman volume export "$WEBUI_VOLUME" | gzip > "${file}.part"; then
    mv "${file}.part" "$file"
  else
    rm -f "${file}.part"
    (( was_active )) && systemctl start "$WEBUI_SERVICE"
    die "Backup failed. Nothing was updated."
  fi
  (( was_active )) && systemctl start "$WEBUI_SERVICE"
  chmod 600 "$file"
  echo "Saved $file ($(du -h "$file" | cut -f1))"
  LAST_BACKUP="$file"

  # Prune old backups, newest first, keep $KEEP.
  ls -1t "${BACKUP_DIR}"/open-webui-*.tar.gz 2>/dev/null | tail -n +"$((KEEP + 1))" | while read -r old; do
    echo "Removing old backup $old"
    rm -f "$old"
  done
}

backup_dropins() {
  # Save every drop-in, whatever it is called (override.conf, vulkan.conf...).
  if [[ -d "$DROPIN_DIR" ]] && dropins_ok; then
    mkdir -p "$BACKUP_DIR"
    rm -rf "$DROPIN_SAVE"
    cp -a "$DROPIN_DIR" "$DROPIN_SAVE"
  fi
}

restore_webui() {
  local file="$1"
  [[ -f "$file" ]] || die "No such file: $file"
  gzip -t "$file" || die "$file is not a valid backup"
  log "Restoring Open WebUI from $file"
  systemctl stop "$WEBUI_SERVICE" || true
  podman rm -f open-webui >/dev/null 2>&1 || true
  podman volume rm -f "$WEBUI_VOLUME" >/dev/null
  podman volume create "$WEBUI_VOLUME" >/dev/null
  gunzip -c "$file" | podman volume import "$WEBUI_VOLUME" -
  systemctl start "$WEBUI_SERVICE"
  if wait_webui; then
    echo "Open WebUI is back up with the restored data."
  else
    warn "Open WebUI did not answer after restore. Check: journalctl -u $WEBUI_SERVICE -n 50"
    return 1
  fi
}

# ---------------------------------------------------------------- ollama
ollama_version() {
  ollama -v 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+[^ ]*' | head -1 || true
}

latest_ollama() {
  curl -fsSL --max-time 20 https://api.github.com/repos/ollama/ollama/releases/latest 2>/dev/null \
    | grep -m1 '"tag_name"' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+[^"]*' || true
}

# Both settings present in some drop-in file on disk.
dropins_ok() {
  grep -qs 'OLLAMA_VULKAN=1' "$DROPIN_DIR"/*.conf \
    && grep -qs 'OLLAMA_IGPU_ENABLE=1' "$DROPIN_DIR"/*.conf
}

# Both settings in the environment systemd actually gives the service.
effective_ok() {
  local env
  env=$(systemctl show ollama -p Environment --value 2>/dev/null || true)
  grep -qw 'OLLAMA_VULKAN=1' <<<"$env" && grep -qw 'OLLAMA_IGPU_ENABLE=1' <<<"$env"
}

update_ollama() {
  local cur new
  cur=$(ollama_version)
  new=$(latest_ollama)
  log "Ollama: installed ${cur:-unknown}, latest ${new:-unknown}"
  if [[ -n "$cur" && -n "$new" && "$cur" == "$new" ]] && (( ! FORCE_OLLAMA )); then
    echo "Ollama is up to date."
    return 0
  fi
  [[ -z "$new" ]] && warn "Could not read the latest version from GitHub; running the installer anyway."

  log "Updating Ollama"
  curl -fsSL https://ollama.com/install.sh | sh || { fail "Ollama installer failed."; return 0; }

  # The installer rewrites ollama.service but should leave the drop-in.
  # Put the saved copy back if it did not.
  if ! dropins_ok && [[ -d "$DROPIN_SAVE" ]]; then
    warn "Ollama drop-ins were changed by the installer. Restoring the saved copies."
    mkdir -p "$DROPIN_DIR"
    cp -a "$DROPIN_SAVE/." "$DROPIN_DIR/"
  fi
  id ollama >/dev/null 2>&1 && usermod -aG render,video ollama
  systemctl daemon-reload
  systemctl restart ollama
  echo "Ollama now $(ollama_version)"
}

# ---------------------------------------------------------------- open webui
update_webui() {
  local old_id new_id
  old_id=$(podman image inspect --format '{{.Id}}' "$WEBUI_IMAGE" 2>/dev/null || true)
  log "Pulling the newest Open WebUI image"
  if ! podman pull -q "$WEBUI_IMAGE" >/dev/null; then
    fail "Could not pull $WEBUI_IMAGE. Open WebUI was left as it was."
    return 0
  fi
  new_id=$(podman image inspect --format '{{.Id}}' "$WEBUI_IMAGE")
  if [[ "$old_id" == "$new_id" ]]; then
    echo "Open WebUI is up to date."
    return 0
  fi

  echo "New image found. Restarting Open WebUI."
  systemctl restart "$WEBUI_SERVICE"
  if wait_webui; then
    echo "Open WebUI is running the new image."
    [[ -n "$old_id" ]] && podman rmi "$old_id" >/dev/null 2>&1 || true
    return 0
  fi

  fail "Open WebUI did not start on the new image. Rolling back."
  if [[ -n "$old_id" ]]; then
    podman tag "$old_id" "$WEBUI_IMAGE"
    # The new version may have migrated the database, so restore it too.
    restore_webui "$LAST_BACKUP" || true
  else
    warn "No old image to go back to. Check: journalctl -u $WEBUI_SERVICE -n 50"
  fi
}

# ---------------------------------------------------------------- verify
pick_model() {
  [[ -n "$TEST_MODEL" ]] && { echo "$TEST_MODEL"; return; }
  local list
  list=$(ollama list 2>/dev/null | tail -n +2 | awk '{print $1}')
  if grep -qx 'qwen3:8b' <<<"$list"; then echo "qwen3:8b"; return; fi
  # Smallest installed model, so the check is quick.
  ollama list 2>/dev/null | tail -n +2 | awk '{
      n=$3; u=$4; s=n; if (u=="GB") s=n*1024; else if (u=="KB") s=n/1024;
      print s, $1 }' | sort -n | head -1 | awk '{print $2}'
}

verify() {
  log "Checking Ollama"
  if ! systemctl is-active --quiet ollama; then
    fail "Ollama service is not running. Check: journalctl -u ollama -n 50"
  else
    effective_ok || fail "The ollama service does not have OLLAMA_VULKAN=1 and OLLAMA_IGPU_ENABLE=1 set. Check: systemctl show ollama -p Environment"
    local i
    for i in $(seq 1 30); do
      curl -fsS --max-time 3 "${OLLAMA_API}/api/version" >/dev/null 2>&1 && break
      sleep 2
    done
    local model
    model=$(pick_model)
    if [[ -z "$model" ]]; then
      warn "No models installed, skipping the GPU check."
    else
      echo "Loading $model for a short test"
      if curl -fsS --max-time 300 "${OLLAMA_API}/api/generate" \
           -d "{\"model\":\"${model}\",\"prompt\":\"Say OK.\",\"stream\":false,\"keep_alive\":\"2m\",\"options\":{\"num_predict\":8}}" \
           >/dev/null; then
        local ps
        ps=$(ollama ps 2>/dev/null | grep -F "$model" || true)
        echo "$ps"
        if grep -q '100% GPU' <<<"$ps"; then
          echo "Ollama runs $model at 100% GPU."
        else
          fail "$model is not at 100% GPU. Check: journalctl -u ollama -b | grep -iE 'vulkan|igpu|inference compute'"
        fi
      else
        fail "Ollama could not run $model."
      fi
    fi
  fi

  log "Checking that the board cannot go to sleep"
  local t bad=""
  for t in sleep.target suspend.target hibernate.target hybrid-sleep.target; do
    [[ "$(systemctl is-enabled "$t" 2>/dev/null || true)" == "masked" ]] || bad+=" $t"
  done
  if [[ -n "$bad" ]]; then
    warn "Sleep is not fully off (not masked:${bad}). Ollama and Open WebUI stop while the board sleeps."
    warn "Fix: sudo systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target"
  else
    echo "Sleep and suspend are off."
  fi

  if (( DO_WEBUI )) && have_webui; then
    log "Checking Open WebUI"
    if wait_webui; then
      echo "Open WebUI answers on port ${WEBUI_PORT}."
    else
      fail "Open WebUI does not answer on port ${WEBUI_PORT}. Check: journalctl -u $WEBUI_SERVICE -n 50"
    fi
  fi
}

# ---------------------------------------------------------------- timer
install_timer() {
  log "Installing weekly update (Sunday 04:00)"
  local self
  self=$(readlink -f "$0")
  [[ "$self" == "$INSTALL_PATH" ]] || install -m 755 "$self" "$INSTALL_PATH"
  cat > /etc/systemd/system/bc250-update.service <<EOF
[Unit]
Description=BC-250: back up Open WebUI, update Ollama and Open WebUI
Wants=network-online.target
After=network-online.target ollama.service

[Service]
Type=oneshot
ExecStart=${INSTALL_PATH}
TimeoutStartSec=1h
EOF
  cat > /etc/systemd/system/bc250-update.timer <<EOF
[Unit]
Description=Weekly BC-250 update and backup

[Timer]
OnCalendar=Sun 04:00
Persistent=true
RandomizedDelaySec=15min

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now bc250-update.timer
  # podman-auto-update would update Open WebUI daily with no backup first.
  if systemctl is-enabled --quiet podman-auto-update.timer 2>/dev/null; then
    systemctl disable --now podman-auto-update.timer
    echo "Turned off podman-auto-update.timer so every Open WebUI update gets a backup first."
  fi
  systemctl list-timers bc250-update.timer --no-pager
  echo "Copied this script to ${INSTALL_PATH}. Re-run --install-timer after you pull repo changes."
}

remove_timer() {
  systemctl disable --now bc250-update.timer 2>/dev/null || true
  rm -f /etc/systemd/system/bc250-update.service /etc/systemd/system/bc250-update.timer "$INSTALL_PATH"
  systemctl daemon-reload
  echo "Weekly update removed. Turn Open WebUI daily auto-update back on with:"
  echo "  sudo systemctl enable --now podman-auto-update.timer"
}

# ---------------------------------------------------------------- main
case "$ACTION" in
  list)
    ls -1lh "${BACKUP_DIR}"/open-webui-*.tar.gz 2>/dev/null || echo "No backups in ${BACKUP_DIR} yet."
    exit 0 ;;
  restore)
    have_webui || die "Open WebUI volume not found."
    restore_webui "$RESTORE_FILE"
    exit $? ;;
  install-timer) install_timer; exit 0 ;;
  remove-timer)  remove_timer;  exit 0 ;;
esac

LAST_BACKUP=""
backup_dropins
if have_webui; then
  backup_webui
else
  warn "No Open WebUI volume found, skipping the chat backup."
  DO_WEBUI=0
fi

if (( DO_UPDATE )); then
  if (( DO_OLLAMA )); then
    if command -v ollama >/dev/null 2>&1; then update_ollama; else warn "Ollama is not installed, skipping."; fi
  fi
  if (( DO_WEBUI )); then update_webui; fi
  verify
fi

if (( FAILED )); then
  log "Finished with problems (see the warnings above). Latest backup: ${LAST_BACKUP:-none}"
  exit 1
fi
log "All done. Latest backup: ${LAST_BACKUP:-none}"
