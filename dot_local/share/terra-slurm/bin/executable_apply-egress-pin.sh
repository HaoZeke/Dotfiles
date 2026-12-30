#!/usr/bin/env bash
# Install and verify systemd cgroup v2 memory/CPU/IO pinning drop-ins for SSH,
# local DNS resolvers, and user egress services on a batch compute host.
#
# Modes:
#   --apply         Install root drop-ins, reload systemd, verify live cgroups
#                   without restarting any live SSH, DNS, or egress service.
#   --check         Read-only audit of installed drop-ins and live cgroup v2
#                   properties (safe unprivileged).
#   --stage-verify  Stage drop-ins in a temporary root and run systemd-analyze
#                   verify without touching /etc (safe unprivileged).
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SHARE_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
BUNDLE_DIR="${EGRESS_PIN_BUNDLE_DIR:-$SHARE_DIR/etc/egress-pin}"
TARGET_UID="${EGRESS_PIN_UID:-${SUDO_UID:-$(id -u)}}"
MODE="apply"

usage() {
    cat <<'USAGE'
Usage: apply-egress-pin.sh [--apply | --check | --stage-verify] [--uid UID]
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --apply) MODE="apply" ;;
        --check) MODE="check" ;;
        --stage-verify) MODE="stage-verify" ;;
        --uid)
            shift
            [ "$#" -gt 0 ] || { printf 'error: --uid requires an argument\n' >&2; exit 2; }
            TARGET_UID="$1"
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf 'error: unknown argument: %s\n' "$1" >&2
            usage >&2
            exit 2
            ;;
    esac
    shift
done

if ! [[ "$TARGET_UID" =~ ^[0-9]+$ ]] || [ "$TARGET_UID" -eq 0 ]; then
    printf 'error: TARGET_UID must be a non-zero integer (got %q); pass --uid UID\n' "$TARGET_UID" >&2
    exit 2
fi

[ -d "$BUNDLE_DIR" ] || { printf 'error: missing bundle directory %s\n' "$BUNDLE_DIR" >&2; exit 1; }

PASSWD_LINE="$(getent passwd "$TARGET_UID" || true)"
[ -n "$PASSWD_LINE" ] || { printf 'error: unknown UID %s\n' "$TARGET_UID" >&2; exit 1; }
TARGET_USER="$(printf '%s' "$PASSWD_LINE" | cut -d: -f1)"
TARGET_GID="$(printf '%s' "$PASSWD_LINE" | cut -d: -f4)"
TARGET_HOME="$(printf '%s' "$PASSWD_LINE" | cut -d: -f6)"

unit_exists() {
    local unit="$1" out
    out="$(systemctl list-unit-files --no-legend -- "$unit" 2>/dev/null || true)"
    grep -Fq "$unit" <<<"$out"
}

unit_is_active() {
    local unit="$1"
    [ "$(systemctl is-active "$unit" 2>/dev/null || true)" = "active" ]
}

# Build list of (source_rel|dest_abs|unit_name|required)
declare -a DROPIN_SPECS=(
    "system.slice.d/50-egress-pin.conf|/etc/systemd/system/system.slice.d/50-egress-pin.conf|system.slice|1"
    "sshd.service.d/50-egress-pin.conf|/etc/systemd/system/sshd.service.d/50-egress-pin.conf|sshd.service|1"
    "ctrld.service.d/50-egress-pin.conf|/etc/systemd/system/ctrld.service.d/50-egress-pin.conf|ctrld.service|0"
    "unbound.service.d/50-egress-pin.conf|/etc/systemd/system/unbound.service.d/50-egress-pin.conf|unbound.service|0"
    "user.slice.d/60-egress-pin.conf|/etc/systemd/system/user.slice.d/60-egress-pin.conf|user.slice|1"
    "user-uid.slice.d/50-egress-pin.conf|/etc/systemd/system/user-${TARGET_UID}.slice.d/50-egress-pin.conf|user-${TARGET_UID}.slice|1"
    "user-service.d/50-egress-pin.conf|/etc/systemd/system/user@${TARGET_UID}.service.d/50-egress-pin.conf|user@${TARGET_UID}.service|1"
)

USER_APP_SRC="$BUNDLE_DIR/user-app.slice.d/50-egress-pin.conf"
USER_APP_DST="$TARGET_HOME/.config/systemd/user/app.slice.d/50-egress-pin.conf"

stage_verify() {
    local stage spec src_rel dst unit req src_abs rc=0
    stage="$(mktemp -d)"

    mkdir -p "$stage/etc/systemd/system" "$stage/user" \
        "$stage/xdg-runtime" "$stage/xdg-config" "$stage/xdg-data" \
        "$stage/xdg-cache" "$stage/xdg-state"
    chmod 0700 "$stage/xdg-runtime"
    for spec in "${DROPIN_SPECS[@]}"; do
        IFS='|' read -r src_rel dst unit req <<<"$spec"
        src_abs="$BUNDLE_DIR/$src_rel"
        if [ ! -f "$src_abs" ]; then
            printf 'FAIL: missing source drop-in %s\n' "$src_abs" >&2
            rm -rf -- "$stage"
            return 1
        fi
        mkdir -p "$stage/etc/systemd/system/${unit}.d"
        cp -- "$src_abs" "$stage/etc/systemd/system/${unit}.d/$(basename -- "$dst")"
    done

    if [ ! -f "$USER_APP_SRC" ]; then
        printf 'FAIL: missing source drop-in %s\n' "$USER_APP_SRC" >&2
        rm -rf -- "$stage"
        return 1
    fi
    mkdir -p "$stage/user/app.slice.d"
    cp -- "$USER_APP_SRC" "$stage/user/app.slice.d/50-egress-pin.conf"

    # Provide minimal unit stubs in staging so systemd-analyze verify parses every
    # drop-in directive without needing root or mutating /etc.
    cat >"$stage/etc/systemd/system/system.slice" <<'EOF'
[Unit]
Description=System Slice Stub
EOF
    cat >"$stage/etc/systemd/system/user.slice" <<'EOF'
[Unit]
Description=User Slice Stub
EOF
    cat >"$stage/etc/systemd/system/user-${TARGET_UID}.slice" <<'EOF'
[Unit]
Description=User UID Slice Stub
EOF
    for svc in sshd.service ctrld.service unbound.service "user@${TARGET_UID}.service"; do
        cat >"$stage/etc/systemd/system/$svc" <<'EOF'
[Unit]
Description=Service Stub
[Service]
ExecStart=/usr/bin/true
EOF
    done
    cat >"$stage/user/app.slice" <<'EOF'
[Unit]
Description=User App Slice Stub
EOF

    local -a sys_units=(
        "$stage/etc/systemd/system/system.slice"
        "$stage/etc/systemd/system/sshd.service"
        "$stage/etc/systemd/system/ctrld.service"
        "$stage/etc/systemd/system/unbound.service"
        "$stage/etc/systemd/system/user.slice"
        "$stage/etc/systemd/system/user-${TARGET_UID}.slice"
        "$stage/etc/systemd/system/user@${TARGET_UID}.service"
    )
    local out=""
    out="$(systemd-analyze verify --man=no --recursive-errors=no "${sys_units[@]}" 2>&1)" || rc=$?
    if [ -n "$out" ]; then
        printf '%s\n' "$out" >&2
        rc=1
    fi
    if [ "$rc" -eq 0 ]; then
        # Provide an isolated XDG environment so `systemd-analyze --user verify`
        # succeeds under sudo when root has no /run/user/0 or XDG_RUNTIME_DIR.
        out="$(env \
            XDG_RUNTIME_DIR="$stage/xdg-runtime" \
            XDG_CONFIG_HOME="$stage/xdg-config" \
            XDG_DATA_HOME="$stage/xdg-data" \
            XDG_CACHE_HOME="$stage/xdg-cache" \
            XDG_STATE_HOME="$stage/xdg-state" \
            systemd-analyze --user verify --man=no --recursive-errors=no "$stage/user/app.slice" 2>&1)" || rc=$?
        if [ -n "$out" ]; then
            printf '%s\n' "$out" >&2
            rc=1
        fi
    fi
    rm -rf -- "$stage"
    if [ "$rc" -ne 0 ]; then
        return "$rc"
    fi
    printf 'PASS: staged systemd-analyze verify passed for all 8 drop-ins (uid=%s)\n' "$TARGET_UID"
}

check_prop() {
    local scope="$1" unit="$2" prop="$3" want="$4" got
    if [ "$scope" = "user" ]; then
        got="$(systemctl --user show "$unit" -p "$prop" --value 2>/dev/null || printf 'UNAVAILABLE')"
    else
        got="$(systemctl show "$unit" -p "$prop" --value 2>/dev/null || printf 'UNAVAILABLE')"
    fi
    if [ "$got" = "$want" ]; then
        printf 'OK   %s %s=%s\n' "$unit" "$prop" "$got"
        return 0
    fi
    printf 'DRIFT %s %s=%s (want %s)\n' "$unit" "$prop" "$got" "$want"
    return 1
}

run_check() {
    local drift=0 spec src_rel dst unit req src_abs

    for spec in "${DROPIN_SPECS[@]}"; do
        IFS='|' read -r src_rel dst unit req <<<"$spec"
        src_abs="$BUNDLE_DIR/$src_rel"
        if [ "$req" -eq 0 ] && ! unit_exists "$unit"; then
            printf 'SKIP %s (unit not installed)\n' "$unit"
            continue
        fi
        if [ -f "$dst" ] && cmp -s "$src_abs" "$dst"; then
            printf 'OK   file %s\n' "$dst"
        else
            printf 'DRIFT file %s (missing or differs from %s)\n' "$dst" "$src_abs"
            drift=1
        fi
    done

    if [ -f "$USER_APP_DST" ] && cmp -s "$USER_APP_SRC" "$USER_APP_DST"; then
        printf 'OK   file %s\n' "$USER_APP_DST"
    else
        printf 'DRIFT file %s (missing or differs from %s)\n' "$USER_APP_DST" "$USER_APP_SRC"
        drift=1
    fi

    check_prop system system.slice MemoryLow 268435456 || drift=1
    check_prop system system.slice IOAccounting yes || drift=1
    check_prop system sshd.service MemoryLow 134217728 || drift=1
    check_prop system sshd.service MemorySwapMax 0 || drift=1
    check_prop system sshd.service CPUWeight 500 || drift=1
    check_prop system sshd.service IOWeight 500 || drift=1
    check_prop system sshd.service OOMScoreAdjust -700 || drift=1

    if unit_is_active ctrld.service; then
        check_prop system ctrld.service MemoryLow 100663296 || drift=1
        check_prop system ctrld.service MemorySwapMax 0 || drift=1
        check_prop system ctrld.service CPUWeight 500 || drift=1
        check_prop system ctrld.service IOWeight 500 || drift=1
    fi
    if unit_is_active unbound.service; then
        check_prop system unbound.service MemoryLow 33554432 || drift=1
        check_prop system unbound.service MemorySwapMax 0 || drift=1
        check_prop system unbound.service CPUWeight 500 || drift=1
        check_prop system unbound.service IOWeight 500 || drift=1
    fi

    check_prop system user.slice MemoryLow 671088640 || drift=1
    check_prop system user.slice IOAccounting yes || drift=1
    check_prop system "user-${TARGET_UID}.slice" MemoryLow 671088640 || drift=1
    check_prop system "user-${TARGET_UID}.slice" IOAccounting yes || drift=1
    check_prop system "user@${TARGET_UID}.service" MemoryLow 536870912 || drift=1
    check_prop system "user@${TARGET_UID}.service" IOAccounting yes || drift=1

    local cg_ctrl="/sys/fs/cgroup/user.slice/user-${TARGET_UID}.slice/user@${TARGET_UID}.service/cgroup.controllers"
    if [ -r "$cg_ctrl" ]; then
        local ctrls
        ctrls="$(cat "$cg_ctrl")"
        if [[ " $ctrls " == *" io "* ]] && [[ " $ctrls " == *" memory "* ]] && [[ " $ctrls " == *" cpu "* ]]; then
            printf 'OK   cgroup controllers (%s): %s\n' "$cg_ctrl" "$ctrls"
        else
            printf 'DRIFT cgroup controllers (%s): %s (want cpu io memory)\n' "$cg_ctrl" "$ctrls"
            drift=1
        fi
    fi

    if [ "$(id -u)" -eq "$TARGET_UID" ]; then
        check_prop user app.slice MemoryLow 536870912 || drift=1
        check_prop user app.slice IOAccounting yes || drift=1
    elif [ "$(id -u)" -eq 0 ] && [ -S "/run/user/${TARGET_UID}/bus" ]; then
        local got_low got_io
        got_low="$(runuser -u "$TARGET_USER" -- env XDG_RUNTIME_DIR="/run/user/${TARGET_UID}" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${TARGET_UID}/bus" systemctl --user show app.slice -p MemoryLow --value 2>/dev/null || printf 'UNAVAILABLE')"
        got_io="$(runuser -u "$TARGET_USER" -- env XDG_RUNTIME_DIR="/run/user/${TARGET_UID}" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${TARGET_UID}/bus" systemctl --user show app.slice -p IOAccounting --value 2>/dev/null || printf 'UNAVAILABLE')"
        if [ "$got_low" = "536870912" ]; then
            printf 'OK   user app.slice MemoryLow=%s\n' "$got_low"
        else
            printf 'DRIFT user app.slice MemoryLow=%s (want 536870912)\n' "$got_low"
            drift=1
        fi
        if [ "$got_io" = "yes" ]; then
            printf 'OK   user app.slice IOAccounting=%s\n' "$got_io"
        else
            printf 'DRIFT user app.slice IOAccounting=%s (want yes)\n' "$got_io"
            drift=1
        fi
    fi

    return "$drift"
}

run_apply() {
    if [ "$(id -u)" -ne 0 ]; then
        printf 'error: --apply requires root; run: sudo %s --uid %s\n' "$0" "$TARGET_UID" >&2
        exit 1
    fi

    stage_verify

    local spec src_rel dst unit req src_abs
    for spec in "${DROPIN_SPECS[@]}"; do
        IFS='|' read -r src_rel dst unit req <<<"$spec"
        src_abs="$BUNDLE_DIR/$src_rel"
        if [ "$req" -eq 0 ] && ! unit_exists "$unit"; then
            printf 'SKIP %s (unit not installed)\n' "$unit"
            continue
        fi
        # Guard: never overwrite existing 50-terra-memory.conf in user.slice.d.
        if [[ "$dst" == */50-terra-memory.conf ]]; then
            printf 'error: refusing to overwrite %s\n' "$dst" >&2
            exit 1
        fi
        install -D -m 0644 -o root -g root -- "$src_abs" "$dst"
        printf 'INSTALLED %s\n' "$dst"
    done

    install -D -m 0644 -o "$TARGET_UID" -g "$TARGET_GID" -- "$USER_APP_SRC" "$USER_APP_DST"
    printf 'INSTALLED %s\n' "$USER_APP_DST"

    # Reload systemd without restarting any live SSH, DNS, or egress service.
    systemctl daemon-reload

    # Ensure live cgroup attributes are active immediately on running units
    # without restarting them (runtime properties clear automatically on reboot
    # while the persistent /etc/systemd/system/*.d drop-ins take over).
    systemctl set-property --runtime system.slice MemoryLow=256M IOAccounting=yes
    systemctl set-property --runtime sshd.service MemorySwapMax=0 MemoryLow=128M CPUWeight=500 IOWeight=500
    if unit_is_active ctrld.service; then
        systemctl set-property --runtime ctrld.service MemorySwapMax=0 MemoryLow=96M CPUWeight=500 IOWeight=500
    fi
    if unit_is_active unbound.service; then
        systemctl set-property --runtime unbound.service MemorySwapMax=0 MemoryLow=32M CPUWeight=500 IOWeight=500
    fi
    systemctl set-property --runtime user.slice MemoryLow=640M IOAccounting=yes
    systemctl set-property --runtime "user-${TARGET_UID}.slice" MemoryLow=640M IOAccounting=yes
    systemctl set-property --runtime "user@${TARGET_UID}.service" MemoryLow=512M IOAccounting=yes

    if [ -S "/run/user/${TARGET_UID}/bus" ]; then
        runuser -u "$TARGET_USER" -- env \
            XDG_RUNTIME_DIR="/run/user/${TARGET_UID}" \
            DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${TARGET_UID}/bus" \
            systemctl --user daemon-reload
        runuser -u "$TARGET_USER" -- env \
            XDG_RUNTIME_DIR="/run/user/${TARGET_UID}" \
            DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${TARGET_UID}/bus" \
            systemctl --user set-property --runtime app.slice MemoryLow=512M IOAccounting=yes
    fi

    printf '\n=== live verification ===\n'
    run_check
}

case "$MODE" in
    stage-verify) stage_verify ;;
    check) run_check ;;
    apply) run_apply ;;
esac
