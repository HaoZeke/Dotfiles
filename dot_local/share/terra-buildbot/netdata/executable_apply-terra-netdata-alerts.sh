#!/usr/bin/env bash
# Idempotently install rgam5terra Netdata health.d alert overrides and the
# user.slice memory drop-in, then reload systemd and Netdata health.
#
# Usage (as root on rgam5terra):
#   sudo ~/.local/share/terra-buildbot/netdata/apply-terra-netdata-alerts.sh
#
# Offline / test mode:
#   apply-terra-netdata-alerts.sh --src-dir DIR --user-slice-conf FILE \
#     --netdata-dir DIR --systemd-dir DIR --no-reload

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="$SCRIPT_DIR"
USER_SLICE_CONF="${SCRIPT_DIR}/../../terra-slurm/etc/user-slice-memory.conf"
NETDATA_DIR="/etc/netdata/health.d"
SYSTEMD_DIR="/etc/systemd/system/user.slice.d"
RELOAD=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --src-dir)
      SRC_DIR="$2"
      shift 2
      ;;
    --user-slice-conf)
      USER_SLICE_CONF="$2"
      shift 2
      ;;
    --netdata-dir)
      NETDATA_DIR="$2"
      shift 2
      ;;
    --systemd-dir)
      SYSTEMD_DIR="$2"
      shift 2
      ;;
    --no-reload)
      RELOAD=0
      shift
      ;;
    -h|--help)
      printf 'usage: %s [--src-dir DIR] [--user-slice-conf FILE] [--netdata-dir DIR] [--systemd-dir DIR] [--no-reload]\n' "$0"
      exit 0
      ;;
    *)
      printf 'unknown argument: %s\n' "$1" >&2
      exit 2
      ;;
  esac
done

if [[ $RELOAD -eq 1 && $EUID -ne 0 ]]; then
  printf 'apply-terra-netdata-alerts.sh: must run as root (or pass --no-reload for dry staging)\n' >&2
  exit 1
fi

HEALTH_FILES=(
  disk-space-buildbot.conf
  file_descriptors.conf
  cpu.conf
  ram.conf
  btrfs.conf
  swap.conf
  systemdunits.conf
  terra-real-faults.conf
)

for name in "${HEALTH_FILES[@]}"; do
  [[ -r "${SRC_DIR}/${name}" ]] || {
    printf 'missing source health config: %s\n' "${SRC_DIR}/${name}" >&2
    exit 1
  }
done
[[ -r "$USER_SLICE_CONF" ]] || {
  printf 'missing user-slice config: %s\n' "$USER_SLICE_CONF" >&2
  exit 1
}

install -d -m 0755 "$NETDATA_DIR" "$SYSTEMD_DIR"

changed=0
install_if_diff() {
  local src=$1 dst=$2
  if [[ -f "$dst" ]] && cmp -s "$src" "$dst"; then
    printf 'unchanged: %s\n' "$dst"
    return 0
  fi
  install -m 0644 "$src" "$dst"
  printf 'installed: %s\n' "$dst"
  changed=$((changed + 1))
}

for name in "${HEALTH_FILES[@]}"; do
  install_if_diff "${SRC_DIR}/${name}" "${NETDATA_DIR}/${name}"
done
install_if_diff "$USER_SLICE_CONF" "${SYSTEMD_DIR}/50-terra-memory.conf"

if [[ $RELOAD -eq 0 ]]; then
  printf 'dry/no-reload complete (changed=%d)\n' "$changed"
  exit 0
fi

systemctl daemon-reload
if command -v netdatacli >/dev/null 2>&1; then
  netdatacli reload-health
else
  systemctl reload netdata
fi

# Verify custom real-fault alarms loaded cleanly when Netdata HTTP API is up.
if command -v curl >/dev/null 2>&1; then
  sleep 2
  alarms=$(curl -fsS "http://127.0.0.1:19999/api/v1/alarms?all" 2>/dev/null || true)
  for expected in \
    terra_kernel_cpu_thrash \
    terra_memory_full_pressure \
    terra_io_full_pressure \
    terra_non_slab_available_memory \
    terra_cpu_tctl_temperature \
    terra_gpu_temperature \
    terra_nvme_temperature \
    terra_nvme_available_spare \
    terra_nvme_media_errors \
    terra_nvme_smart_failed; do
    if [[ -n "$alarms" ]] && ! grep -q "\"${expected}\"" <<<"$alarms"; then
      printf 'warning: expected alarm %s not found in Netdata API yet\n' "$expected" >&2
    fi
  done
fi

printf 'applied terra Netdata alerts and user.slice drop-in (changed=%d)\n' "$changed"
