#!/usr/bin/env bash
# Idempotently install rgam5terra Netdata health.d alert overrides and the
# user.slice memory drop-in, then reload systemd and Netdata health.
#
# Usage (as root on rgam5terra):
#   sudo ~/.local/share/terra-buildbot/netdata/apply-terra-netdata-alerts.sh
#
# Offline / test mode:
#   apply-terra-netdata-alerts.sh --src-dir DIR --user-slice-conf FILE \
#     --netdata-dir DIR --systemd-dir DIR --notify-conf FILE --env-file FILE --no-reload

set -euo pipefail

resolve_default_env_file() {
  local target_home="${HOME}"
  if [[ -n "${SUDO_USER:-}" ]]; then
    local sudo_home=""
    sudo_home="$(getent passwd "${SUDO_USER}" | cut -d: -f6 || true)"
    if [[ -n "${sudo_home}" ]]; then
      target_home="${sudo_home}"
    fi
  fi
  printf '%s/.config/terra-observability/env' "${target_home}"
}

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="$SCRIPT_DIR"
USER_SLICE_CONF="${SCRIPT_DIR}/../../terra-slurm/etc/user-slice-memory.conf"
NETDATA_DIR="/etc/netdata/health.d"
STATSD_DIR="/etc/netdata/statsd.d"
SYSTEMD_DIR="/etc/systemd/system/user.slice.d"
NOTIFY_CONF="/etc/netdata/health_alarm_notify.conf"
ENV_FILE="$(resolve_default_env_file)"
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
    --statsd-dir)
      STATSD_DIR="$2"
      shift 2
      ;;
    --systemd-dir)
      SYSTEMD_DIR="$2"
      shift 2
      ;;
    --notify-conf)
      NOTIFY_CONF="$2"
      shift 2
      ;;
    --env-file)
      ENV_FILE="$2"
      shift 2
      ;;
    --no-reload)
      RELOAD=0
      shift
      ;;
    -h|--help)
      printf 'usage: %s [--src-dir DIR] [--user-slice-conf FILE] [--netdata-dir DIR] [--statsd-dir DIR] [--systemd-dir DIR] [--notify-conf FILE] [--env-file FILE] [--no-reload]\n' "$0"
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
[[ -r "${SRC_DIR}/statsd-terra.conf" ]] || {
  printf 'missing source statsd config: %s\n' "${SRC_DIR}/statsd-terra.conf" >&2
  exit 1
}
[[ -r "$USER_SLICE_CONF" ]] || {
  printf 'missing user-slice config: %s\n' "$USER_SLICE_CONF" >&2
  exit 1
}

install -d -m 0755 "$NETDATA_DIR" "$STATSD_DIR" "$SYSTEMD_DIR"

changed=0
statsd_changed=0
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
before_statsd=$changed
install_if_diff "${SRC_DIR}/statsd-terra.conf" "${STATSD_DIR}/statsd-terra.conf"
if [[ $changed -gt $before_statsd ]]; then
  statsd_changed=1
fi
install_if_diff "$USER_SLICE_CONF" "${SYSTEMD_DIR}/50-terra-memory.conf"

# Render CRITICAL-only Telegram health_alarm_notify.conf from runtime env file
# without ever printing or checking credentials into git.
if [[ -n "$NOTIFY_CONF" && -r "$ENV_FILE" ]]; then
  tg_token=""
  tg_chat=""
  # Read token and chat id inside a subshell to avoid polluting the script env.
  eval "$(
    set +x
    # shellcheck disable=SC1090
    source "$ENV_FILE" 2>/dev/null || true
    printf 'tg_token=%q\n' "${TERRA_TELEGRAM_BOT_TOKEN:-}"
    printf 'tg_chat=%q\n' "${TERRA_TELEGRAM_CHAT_ID:-}"
  )"
  if [[ -n "$tg_token" && -n "$tg_chat" ]]; then
    install -d -m 0755 "$(dirname -- "$NOTIFY_CONF")"
    tmp_notify="$(mktemp "$(dirname -- "$NOTIFY_CONF")/.health_alarm_notify.XXXXXX")"
    chmod 0600 "$tmp_notify"
    {
      printf '# Managed by apply-terra-netdata-alerts.sh\n'
      printf '# CRITICAL-only Telegram routing for hardware/SMART/Btrfs-device/core-systemd faults.\n'
      printf 'SEND_TELEGRAM="YES"\n'
      printf 'TELEGRAM_BOT_TOKEN="%s"\n' "$tg_token"
      printf 'DEFAULT_RECIPIENT_TELEGRAM="disabled"\n'
      printf 'role_recipients_telegram[sysadmin]="disabled"\n'
      printf 'role_recipients_telegram[critical_hw]="%s|critical"\n' "$tg_chat"
    } >"$tmp_notify"
    if [[ -f "$NOTIFY_CONF" ]] && cmp -s "$tmp_notify" "$NOTIFY_CONF"; then
      printf 'unchanged: %s\n' "$NOTIFY_CONF"
      unlink "$tmp_notify"
    else
      install -m 0640 "$tmp_notify" "$NOTIFY_CONF"
      unlink "$tmp_notify"
      if [[ $EUID -eq 0 ]] && getent group netdata >/dev/null 2>&1; then
        chgrp netdata "$NOTIFY_CONF"
      fi
      printf 'installed: %s\n' "$NOTIFY_CONF"
      changed=$((changed + 1))
    fi
  fi
fi

if [[ $RELOAD -eq 0 ]]; then
  printf 'dry/no-reload complete (changed=%d)\n' "$changed"
  exit 0
fi

systemctl daemon-reload
systemctl reset-failed hz-disk-emergency.timer 2>/dev/null || true
if [[ $statsd_changed -eq 1 ]]; then
  systemctl restart netdata
elif command -v netdatacli >/dev/null 2>&1; then
  netdatacli reload-health
else
  systemctl reload netdata
fi

# Verify custom real-fault alarms loaded cleanly when Netdata HTTP API is up.
if command -v curl >/dev/null 2>&1; then
  expected_alarms=(
    terra_kernel_cpu_thrash
    terra_memory_full_pressure
    terra_io_full_pressure
    terra_non_slab_available_memory
    terra_cpu_tctl_temperature
    terra_gpu_temperature
    terra_nvme_temperature
    terra_nvme_available_spare
    terra_nvme_media_errors
    terra_nvme_smart_failed
    terra_slurm_node_drained
  )
  max_wait=5
  if [[ $statsd_changed -eq 1 ]]; then
    max_wait=20
  fi
  sleep 1
  deadline=$((SECONDS + max_wait))
  alarms=""
  while :; do
    alarms=$(curl -fsS "http://127.0.0.1:19999/api/v1/alarms?all" 2>/dev/null || true)
    missing=0
    if [[ -z "$alarms" ]]; then
      missing=1
    else
      for expected in "${expected_alarms[@]}"; do
        if ! grep -q "\"${expected}\"" <<<"$alarms"; then
          missing=1
          break
        fi
      done
    fi
    if [[ $missing -eq 0 || $SECONDS -ge $deadline ]]; then
      break
    fi
    sleep 1
  done
  for expected in "${expected_alarms[@]}"; do
    if [[ -n "$alarms" ]] && ! grep -q "\"${expected}\"" <<<"$alarms"; then
      printf 'warning: expected alarm %s not found in Netdata API yet\n' "$expected" >&2
    fi
  done
fi

printf 'applied terra Netdata alerts and user.slice drop-in (changed=%d)\n' "$changed"
