#!/usr/bin/env bash
#
# setup-hibernate.sh — Configure hibernation on Dell XPS 13 Plus 9320 (Ubuntu 24.04)
#
# Reference implementation. Read README.md before running. Idempotent:
# safe to re-run; existing config files are detected and skipped (use
# FORCE=1 to overwrite). The script exits early if any step would do
# something destructive without confirmation.
#
# ⚠️ This will break the internal IPU6 camera until reboot, every time
# you hibernate. See README.md "Camera caveat" section.
#
# Usage:
#   sudo ./setup-hibernate.sh                 # 20 GB swapfile, default
#   sudo SWAP_SIZE_GB=10 ./setup-hibernate.sh # custom swapfile size
#   sudo FORCE=1 ./setup-hibernate.sh         # overwrite existing config
#
set -euo pipefail

SWAP_SIZE_GB="${SWAP_SIZE_GB:-20}"
SWAP_PATH="${SWAP_PATH:-/swapfile}"
FORCE="${FORCE:-0}"

require_root() {
  if [[ $EUID -ne 0 ]]; then
    echo "[ERR] Run as root: sudo $0" >&2
    exit 1
  fi
}

confirm() {
  local prompt="$1"
  read -r -p "$prompt [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]]
}

ensure_swapfile() {
  if [[ -f "$SWAP_PATH" ]]; then
    local size_bytes
    size_bytes=$(stat -c%s "$SWAP_PATH")
    local size_gb=$((size_bytes / 1024 / 1024 / 1024))
    echo "[OK] Swapfile exists: $SWAP_PATH (${size_gb} GB)"
    if [[ "$size_gb" -lt "$SWAP_SIZE_GB" && "$FORCE" != "1" ]]; then
      echo "[WARN] Existing swapfile is smaller than requested ${SWAP_SIZE_GB} GB."
      echo "       Re-run with FORCE=1 to recreate it."
      exit 1
    fi
    return
  fi

  echo "[INFO] Creating ${SWAP_SIZE_GB} GB swapfile at $SWAP_PATH"
  fallocate -l "${SWAP_SIZE_GB}G" "$SWAP_PATH"
  chmod 600 "$SWAP_PATH"
  mkswap "$SWAP_PATH"
  swapon "$SWAP_PATH"

  if ! grep -q "^${SWAP_PATH} " /etc/fstab; then
    echo "${SWAP_PATH} none swap sw 0 0" >> /etc/fstab
    echo "[OK] Added to /etc/fstab"
  fi
}

compute_resume_params() {
  local offset root_part
  offset=$(filefrag -v "$SWAP_PATH" | awk '$1=="0:"{print $4}' | tr -d .)
  root_part=$(findmnt -no SOURCE /)

  if [[ -z "$offset" || -z "$root_part" ]]; then
    echo "[ERR] Could not compute resume_offset / resume partition" >&2
    exit 1
  fi

  echo "[INFO] resume=$root_part resume_offset=$offset"
  RESUME_PART="$root_part"
  RESUME_OFFSET="$offset"
}

update_grub_cmdline() {
  local grub=/etc/default/grub
  cp "$grub" "${grub}.backup-$(date +%s)"

  # Strip any old resume= / resume_offset= from GRUB_CMDLINE_LINUX_DEFAULT
  local current
  current=$(grep '^GRUB_CMDLINE_LINUX_DEFAULT=' "$grub" | sed 's/^GRUB_CMDLINE_LINUX_DEFAULT="//; s/"$//')
  current=$(echo "$current" | sed -E 's/\bresume=[^ ]*//g; s/\bresume_offset=[^ ]*//g; s/  +/ /g; s/^ //; s/ $//')

  local new="${current} resume=${RESUME_PART} resume_offset=${RESUME_OFFSET}"
  new=$(echo "$new" | sed 's/  */ /g; s/^ //; s/ $//')

  sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"${new}\"|" "$grub"
  echo "[OK] Updated GRUB_CMDLINE_LINUX_DEFAULT"
  echo "     ${new}"
}

write_drop_in() {
  local path="$1" content="$2"
  if [[ -f "$path" && "$FORCE" != "1" ]]; then
    echo "[OK] Exists: $path (use FORCE=1 to overwrite)"
    return
  fi
  mkdir -p "$(dirname "$path")"
  printf '%s' "$content" > "$path"
  echo "[OK] Wrote $path"
}

write_sleep_conf() {
  write_drop_in /etc/systemd/sleep.conf.d/hibernate-enable.conf '[Sleep]
AllowHibernation=yes
HibernateMode=shutdown
HibernateDelaySec=30min
'
}

write_logind_conf() {
  write_drop_in /etc/systemd/logind.conf.d/lid.conf '[Login]
HandleLidSwitch=hibernate
HandleLidSwitchExternalPower=suspend-then-hibernate
IdleAction=ignore
IdleActionSec=30min
'
}

write_hibernate_override() {
  write_drop_in /etc/systemd/system/systemd-hibernate.service.d/override.conf '[Service]
ExecStart=
ExecStart=/bin/sh -c '"'"'run-parts --arg=pre --arg=hibernate /usr/lib/systemd/system-sleep; echo shutdown > /sys/power/disk; echo disk > /sys/power/state; run-parts --arg=post --arg=hibernate /usr/lib/systemd/system-sleep'"'"'
'
}

main() {
  require_root

  echo "=================================================================="
  echo "Hibernate setup for Dell XPS 13 Plus 9320 (Ubuntu 24.04)"
  echo "=================================================================="
  echo
  echo "⚠️  Hibernate breaks the internal IPU6 camera until reboot."
  echo "    See README.md > 'Camera caveat' for details."
  echo
  if ! confirm "Continue?"; then
    echo "Aborted."
    exit 0
  fi

  ensure_swapfile
  compute_resume_params
  update_grub_cmdline
  write_sleep_conf
  write_logind_conf
  write_hibernate_override

  echo
  echo "[INFO] Regenerating GRUB and initramfs..."
  update-grub
  update-initramfs -u

  echo
  echo "[INFO] Reloading systemd..."
  systemctl daemon-reload
  systemctl restart systemd-logind

  echo
  echo "=================================================================="
  echo "Done. Test with:  sudo systemctl hibernate -i"
  echo "=================================================================="
}

main "$@"
