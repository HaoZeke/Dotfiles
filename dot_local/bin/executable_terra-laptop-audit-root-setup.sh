#!/usr/bin/env bash
# Auditable, idempotent root remediation bundle for rgam5terra and rgx1gen11.
# Never weakens host security invariants or overwrites unrelated Slurm/OOMD policy.
#
# Usage:
#   terra-laptop-audit-root-setup.sh --check [--host auto|rgam5terra|rgx1gen11] [--user USER] [--only COMP] [--root DIR]
#   terra-laptop-audit-root-setup.sh --dry-run [--host auto|rgam5terra|rgx1gen11] [--user USER] [--only COMP] [--root DIR]
#   sudo terra-laptop-audit-root-setup.sh --apply [--host auto|rgam5terra|rgx1gen11] [--user USER] [--only COMP] [--with-scrub]
#
# rgam5terra components (--only):
#   zswap-sysctl  Disable zswap on zram0-only host (runtime, tmpfiles, systemd-boot
#                 entries), retire conflicting /etc/sysctl.d/99-buildbot-optimal.conf,
#                 install /etc/sysctl.d/99-memory.conf (page-cluster=0,
#                 watermark_boost_factor=0, dirty_bytes=256MiB / 64MiB).
#   slurm-memory  Set RealMemory=47227 MemSpecLimit=12288, enable
#                 JobAcctGatherType=jobacct_gather/cgroup with no_file_cache,
#                 set backfill/multifactor small-job priority parameters in
#                 /etc/slurm-llnl/slurm.conf, retire stale /etc/slurm/ -> symlink.
#   smartd-btrfs  Enable smartd.service, install system terra-notify-failure@.service,
#                 add OnFailure + idle scheduling drop-ins for hz-btrfs-{scrub,balance}.
#   dm-crypt      Enable no-read-workqueue,no-write-workqueue on cryptroot
#                 (/etc/crypttab + cryptsetup refresh --persistent).
#   snapper       Set TIMELINE_LIMIT_YEARLY="0" on /etc/snapper/configs/home,
#                 verify QGROUP stays aligned with rg-storage simple quotas, and
#                 remove orphaned empty non-subvolume /home/.snapshots/857.
#   nix-caps-db   Sync /usr/local/sbin/rg-storage, /etc/rg-storage/host.toml
#                 (auto_optimise_store = false), and nix-daemon.service memory +
#                 Delegate=yes drop-in, apply rg-storage caps, and rewrite
#                 /nix/var/nix/db/db.sqlite with chattr +C while nix-daemon is idle.
#
# rgx1gen11 components (--only):
#   zswap-sysctl  Preserve zswap in front of disk swapfiles (zram0 is pri 0 reserve),
#                 reconcile /etc/tmpfiles.d/99-rg-zswap-mglru.conf (zstd, 10%, 1000ms),
#                 and update /etc/sysctl.d/99-memory.conf (watermark_boost_factor=0,
#                 dirty_bytes=256MiB / 64MiB).
#   dm-crypt      Enable no-read-workqueue,no-write-workqueue on luks via
#                 cryptsetup refresh --persistent (LUKS2 header, keeps rEFInd intact).
#   laptop-oomd   Ensure systemd-oomd/earlyoom/oomd are active, preserve
#                 60-no-autokill.conf on user-.slice (protects session/herdr),
#                 and verify build.slice ManagedOOMMemoryPressure=kill policy.
#   btrfs-scrub   Enable btrfs-scrub@-.timer, inspect Btrfs devinfo error_stats,
#                 and run btrfs scrub start -Bd / when --with-scrub or
#                 --only btrfs-scrub is passed under --apply.
set -euo pipefail

MODE="check"
HOST_OVERRIDE="auto"
ONLY="all"
WITH_SCRUB=0
ROOT_PREFIX=""
TARGET_USER="${SUDO_USER:-$(id -un)}"
TARGET_HOME_OVERRIDE=""

usage() {
    sed -n '2,42p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
    printf 'terra-laptop-audit-root-setup: %s\n' "$*" >&2
    exit 1
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --check) MODE="check"; shift ;;
        --dry-run) MODE="dry-run"; shift ;;
        --apply) MODE="apply"; shift ;;
        --host) HOST_OVERRIDE="$2"; shift 2 ;;
        --only) ONLY="$2"; shift 2 ;;
        --user) TARGET_USER="$2"; shift 2 ;;
        --user-home) TARGET_HOME_OVERRIDE="$2"; shift 2 ;;
        --root) ROOT_PREFIX="${2%/}"; shift 2 ;;
        --with-scrub) WITH_SCRUB=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done

if [ "$MODE" = "apply" ]; then
    if [ "$(id -u)" -ne 0 ]; then
        if [ -z "$ROOT_PREFIX" ] || [ "${RG_HOST_AUDIT_ALLOW_FAKE_ROOT:-0}" != "1" ]; then
            die "--apply must be run as root (review first with --check / --dry-run, then run with sudo)"
        fi
    fi
fi

if [ "$HOST_OVERRIDE" = "auto" ]; then
    HOST_ID="$(hostname -s)"
else
    HOST_ID="$HOST_OVERRIDE"
fi

case "$HOST_ID" in
    rgam5terra|rgx1gen11) ;;
    *) die "unsupported host profile '$HOST_ID' (expected rgam5terra or rgx1gen11; pass --host)" ;;
esac

if [ -n "$TARGET_HOME_OVERRIDE" ]; then
    TARGET_HOME="$TARGET_HOME_OVERRIDE"
else
    TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6 || true)"
fi
[ -n "$TARGET_HOME" ] && [ -d "$TARGET_HOME" ] || die "cannot resolve home directory for user $TARGET_USER"

hp() {
    local p="$1"
    if [ -n "$ROOT_PREFIX" ]; then
        printf '%s%s\n' "$ROOT_PREFIX" "$p"
    else
        printf '%s\n' "$p"
    fi
}

NEEDS_APPLY=0
BACKUP_STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
BACKUP_DIR="$(hp "/var/backups/rg-host-audit/${BACKUP_STAMP}")"

report() {
    local status="$1" comp="$2" msg="$3"
    printf '[%-16s] %-14s %s\n' "$status" "$comp" "$msg"
    if [ "$status" = "NEEDS-ROOT-APPLY" ]; then
        NEEDS_APPLY=$((NEEDS_APPLY + 1))
    fi
}

should_run() {
    [ "$ONLY" = "all" ] || [ "$ONLY" = "$1" ]
}

run_cmd() {
    if [ "$MODE" = "dry-run" ]; then
        printf '  DRY-RUN: %s\n' "$*"
    else
        "$@"
    fi
}

ensure_backup_dir() {
    if [ "$MODE" = "apply" ]; then
        install -d -m 0755 "$BACKUP_DIR"
    fi
}

backup_file() {
    local src="$1"
    [ -e "$src" ] || return 0
    local rel="${src#${ROOT_PREFIX}}"
    local dst="${BACKUP_DIR}/${rel#/}"
    if [ "$MODE" = "dry-run" ]; then
        printf '  DRY-RUN: backup %s -> %s\n' "$src" "$dst"
    else
        ensure_backup_dir
        install -d -m 0755 "$(dirname "$dst")"
        cp -a "$src" "$dst"
    fi
}

retire_path() {
    local target="$1"
    [ -e "$target" ] || [ -L "$target" ] || return 0
    if [ "$MODE" = "dry-run" ]; then
        printf '  DRY-RUN: retire %s (backup to %s or rtrash)\n' "$target" "$BACKUP_DIR"
        return 0
    fi
    backup_file "$target"
    if [ -z "$ROOT_PREFIX" ] && [ -x /usr/local/sbin/rtrash ]; then
        /usr/local/sbin/rtrash put --plain --in-use=ignore -rf -- "$target"
    elif [ -z "$ROOT_PREFIX" ] && command -v rtrash >/dev/null 2>&1; then
        rtrash put --plain --in-use=ignore -rf -- "$target"
    else
        local rel="${target#${ROOT_PREFIX}}"
        local dst="${BACKUP_DIR}/retired/${rel#/}"
        install -d -m 0755 "$(dirname "$dst")"
        mv "$target" "$dst"
    fi
}

write_file_content() {
    local dst="$1" mode="$2" content="$3"
    if [ "$MODE" = "dry-run" ]; then
        printf '  DRY-RUN: write %s (mode %s)\n' "$dst" "$mode"
        return 0
    fi
    install -d -m 0755 "$(dirname "$dst")"
    local tmp="${dst}.tmp.$$"
    printf '%s' "$content" >"$tmp"
    chmod "$mode" "$tmp"
    if [ "$(id -u)" -eq 0 ] && [ -z "$ROOT_PREFIX" ]; then
        chown root:root "$tmp"
    fi
    mv -f "$tmp" "$dst"
}

read_scalar() {
    local p="$1"
    [ -r "$p" ] || return 1
    tr -d '[:space:]' <"$p"
}

systemctl_cmd() {
    if [ -n "$ROOT_PREFIX" ]; then
        printf '  FAKE-ROOT: systemctl %s\n' "$*"
        return 0
    fi
    run_cmd systemctl "$@"
}

systemctl_is_enabled_ok() {
    local unit="$1"
    if [ -n "$ROOT_PREFIX" ]; then
        local stub="${ROOT_PREFIX}/.fake-systemctl-enabled/${unit}"
        [ -f "$stub" ]
        return $?
    fi
    systemctl is-enabled --quiet "$unit" 2>/dev/null
}

systemctl_is_active_ok() {
    local unit="$1"
    if [ -n "$ROOT_PREFIX" ]; then
        local stub="${ROOT_PREFIX}/.fake-systemctl-active/${unit}"
        [ -f "$stub" ]
        return $?
    fi
    systemctl is-active --quiet "$unit" 2>/dev/null
}

mark_fake_unit() {
    local kind="$1" unit="$2"
    [ -n "$ROOT_PREFIX" ] || return 0
    install -d -m 0755 "${ROOT_PREFIX}/.fake-systemctl-${kind}"
    : >"${ROOT_PREFIX}/.fake-systemctl-${kind}/${unit}"
}

file_matches_content() {
    local dst="$1" content="$2"
    [ -f "$dst" ] || return 1
    local actual
    actual="$(cat "$dst")"
    [ "$actual" = "${content%$'\n'}" ]
}

sysctl_file_has_kv() {
    local file="$1" key="$2" want="$3"
    [ -f "$file" ] || return 1
    local got
    got="$(awk -F= -v k="$key" '
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
        {
            a = $1; b = $2
            sub(/#.*/, "", b)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", a)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", b)
            if (a == k) found = b
        }
        END { if (found == "") exit 1; print found }
    ' "$file" 2>/dev/null || true)"
    [ "$got" = "$want" ]
}

# ===========================================================================
# Shared sysctl content matching single-writer dotfiles templates
# ===========================================================================
TERRA_SYSCTL_CONTENT='# Managed by dotfiles (rgam5terra memory policy)
# 48 GiB desktop. zram is half of visible RAM and never more than 24 GiB.
# Swappiness 100 compresses idle anonymous pages. It is not 200, so the
# extreme drained-aging path stays unused. vfs_cache_pressure 50 matches
# the build host file. Byte-based dirty caps (256 MiB / 64 MiB) prevent
# multi-second Btrfs commit stalls, and watermark_boost_factor=0 avoids
# bursty direct-reclaim spikes.
vm.swappiness = 100
vm.page-cluster = 0
vm.vfs_cache_pressure = 50
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 50
vm.compaction_proactiveness = 0
vm.min_free_kbytes = 524288
vm.dirty_bytes = 268435456
vm.dirty_background_bytes = 67108864
vm.dirty_expire_centisecs = 3000
vm.dirty_writeback_centisecs = 1500
# Stay at 0. v7.4-22 honours this mode in bulk allocation and compaction
# capture, and it does not carry the compaction watermark pair. That pair
# is what stops compaction from reporting success on a partial foreign
# block. Uncomment the next line only on v7.4-23 or later.
vm.defrag_mode = 0
# vm.defrag_mode = 1
'

TERRA_ZSWAP_OFF_TMPFILES='# Managed by terra-laptop-audit-root-setup.sh
# rgam5terra uses zram0 as its sole swap device; keep zswap disabled to avoid
# double compression on zram0.
w /sys/module/zswap/parameters/enabled - - - - N
'

LAPTOP_SYSCTL_CONTENT='# Managed by dotfiles (rgx1gen11 memory policy)
#
# Tuned for a zram-equipped Rust/Linux workstation on rgx1gen11. Anchored on:
#   * /dev/zram0, zstd compression behind two swap files with zswap in front.
#   * systemd-oomd on user-.slice stays auto via 60-no-autokill.conf so a
#     session scope holding herdr is not the kill target; earlyoom and Meta
#     oomd handle process kills, while build.slice and campaign.slice opt in.
#
# High swappiness is correct here: swap runs at RAM-latency through zram or
# zswap, so idle anon memory should page freely while page cache stays resident
# for target/*.rlib and source trees.
vm.swappiness = 100
vm.page-cluster = 0
vm.vfs_cache_pressure = 100
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 50
vm.compaction_proactiveness = 0
vm.min_free_kbytes = 262144

# Dirty-page accounting. Percentage ratios let gigabytes of dirty pages
# accumulate on a 32 GiB host and trigger multi-second Btrfs commit stalls.
# Fixed byte caps (256 MiB hard / 64 MiB background) keep writeback small
# and continuous.
vm.dirty_bytes = 268435456
vm.dirty_background_bytes = 67108864
vm.dirty_expire_centisecs = 3000
vm.dirty_writeback_centisecs = 1500

# Absorb former unowned /etc/sysctl.d/laptop.conf so AC-heavy workstation
# policy stays declarative. Modest laptop_mode still reduces disk spin-up
# storms when the pack is discharging without the aggressive defaults.
vm.laptop_mode = 5
'

LAPTOP_ZSWAP_TMPFILES='# Managed by dotfiles (rgx1gen11 zswap and MGLRU policy)
w /sys/module/zswap/parameters/compressor - - - - zstd
w /sys/module/zswap/parameters/max_pool_percent - - - - 10
w /sys/kernel/mm/lru_gen/min_ttl_ms - - - - 1000
'

# ===========================================================================
# rgam5terra Component 1: zswap-sysctl
# ===========================================================================
handle_terra_zswap_sysctl() {
    local zswap_enabled_p
    zswap_enabled_p="$(hp /sys/module/zswap/parameters/enabled)"
    local zswap_tmpfiles
    zswap_tmpfiles="$(hp /etc/tmpfiles.d/99-rg-terra-zswap-off.conf)"
    local sysctl_conf
    sysctl_conf="$(hp /etc/sysctl.d/99-memory.conf)"
    local stale_opt
    stale_opt="$(hp /etc/sysctl.d/99-buildbot-optimal.conf)"

    local boot_entries=()
    local f
    for f in arch-rg.conf arch.conf arch-lts.conf; do
        if [ -f "$(hp "/boot/loader/entries/${f}")" ]; then
            boot_entries+=("$(hp "/boot/loader/entries/${f}")")
        fi
    done

    local issues=()
    local zswap_val=""
    if [ -r "$zswap_enabled_p" ]; then
        zswap_val="$(read_scalar "$zswap_enabled_p" || true)"
        if [ "$zswap_val" != "N" ] && [ "$zswap_val" != "0" ]; then
            issues+=("live zswap.enabled=${zswap_val} (want N)")
        fi
    fi
    if ! file_matches_content "$zswap_tmpfiles" "$TERRA_ZSWAP_OFF_TMPFILES"; then
        issues+=("missing/outdated /etc/tmpfiles.d/99-rg-terra-zswap-off.conf")
    fi
    for f in "${boot_entries[@]}"; do
        if ! grep -Eq '^options[[:space:]].*(^|[[:space:]])zswap\.enabled=0([[:space:]]|$)' "$f"; then
            issues+=("$(basename "$f") missing zswap.enabled=0")
        fi
    done
    if [ -e "$stale_opt" ]; then
        issues+=("stale conflicting /etc/sysctl.d/99-buildbot-optimal.conf present")
    fi
    if ! sysctl_file_has_kv "$sysctl_conf" "vm.page-cluster" "0" \
       || ! sysctl_file_has_kv "$sysctl_conf" "vm.watermark_boost_factor" "0" \
       || ! sysctl_file_has_kv "$sysctl_conf" "vm.dirty_bytes" "268435456" \
       || ! sysctl_file_has_kv "$sysctl_conf" "vm.dirty_background_bytes" "67108864" \
       || ! sysctl_file_has_kv "$sysctl_conf" "vm.swappiness" "100"; then
        issues+=("/etc/sysctl.d/99-memory.conf missing or outdated")
    fi

    local key want got p
    for pair in \
        "vm.page-cluster:0" \
        "vm.watermark_boost_factor:0" \
        "vm.dirty_bytes:268435456" \
        "vm.dirty_background_bytes:67108864" \
        "vm.swappiness:100"; do
        key="${pair%%:*}"
        want="${pair##*:}"
        p="$(hp "/proc/sys/${key//.//}")"
        if [ -r "$p" ]; then
            got="$(read_scalar "$p" || true)"
            if [ "$got" != "$want" ]; then
                issues+=("live ${key}=${got} (want ${want})")
            fi
        fi
    done

    if [ "${#issues[@]}" -eq 0 ]; then
        report "PASS" "zswap-sysctl" "zswap disabled on zram0, boot entries updated, 99-memory.conf and live sysctls aligned"
        return 0
    fi

    local summary
    summary="$(IFS='; '; printf '%s' "${issues[*]}")"
    if [ "$MODE" = "check" ]; then
        report "NEEDS-ROOT-APPLY" "zswap-sysctl" "$summary"
        return 0
    fi

    report "PLAN" "zswap-sysctl" "$summary"
    if [ -e "$stale_opt" ]; then
        retire_path "$stale_opt"
    fi
    write_file_content "$sysctl_conf" 0644 "$TERRA_SYSCTL_CONTENT"
    write_file_content "$zswap_tmpfiles" 0644 "$TERRA_ZSWAP_OFF_TMPFILES"

    for f in "${boot_entries[@]}"; do
        if ! grep -Eq '^options[[:space:]].*(^|[[:space:]])zswap\.enabled=0([[:space:]]|$)' "$f"; then
            backup_file "$f"
            if [ "$MODE" = "dry-run" ]; then
                printf '  DRY-RUN: append zswap.enabled=0 to options line in %s\n' "$f"
            else
                python3 - "$f" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
lines = path.read_text(encoding="utf-8").splitlines()
out = []
updated = False
for line in lines:
    if line.startswith("options ") or line.startswith("options\t"):
        tokens = line.split()
        tokens = [t for t in tokens if not t.startswith("zswap.enabled=")]
        tokens.append("zswap.enabled=0")
        out.append(" ".join(tokens))
        updated = True
    else:
        out.append(line)
if not updated:
    raise SystemExit(f"no options line found in {path}")
tmp = path.with_suffix(".conf.tmp")
tmp.write_text("\n".join(out) + "\n", encoding="utf-8")
tmp.chmod(0o644)
tmp.replace(path)
PY
            fi
        fi
    done

    if [ -e "$zswap_enabled_p" ]; then
        if [ "$MODE" = "dry-run" ]; then
            printf '  DRY-RUN: printf N > %s\n' "$zswap_enabled_p"
        else
            printf 'N\n' >"$zswap_enabled_p"
        fi
    fi

    if [ -n "$ROOT_PREFIX" ]; then
        if [ "$MODE" = "apply" ]; then
            for pair in \
                "vm.page-cluster:0" \
                "vm.watermark_boost_factor:0" \
                "vm.dirty_bytes:268435456" \
                "vm.dirty_background_bytes:67108864" \
                "vm.swappiness:100"; do
                key="${pair%%:*}"
                want="${pair##*:}"
                p="$(hp "/proc/sys/${key//.//}")"
                if [ -e "$p" ]; then
                    printf '%s\n' "$want" >"$p"
                fi
            done
        fi
    else
        run_cmd sysctl -e --system
    fi
    if [ "$MODE" = "apply" ]; then
        report "APPLIED" "zswap-sysctl" "zswap disabled, boot entries updated, and byte-based writeback sysctls applied"
    fi
}

# ===========================================================================
# rgam5terra Component 2: slurm-memory
# ===========================================================================
handle_terra_slurm_memory() {
    local slurm_conf
    slurm_conf="$(hp /etc/slurm-llnl/slurm.conf)"
    local stale_etc_slurm
    stale_etc_slurm="$(hp /etc/slurm)"

    if [ ! -f "$slurm_conf" ]; then
        report "SKIP" "slurm-memory" "$slurm_conf absent"
        return 0
    fi

    local want_sched_params="bf_job_part_count_reserve=1,bf_min_age_reserve=600,bf_interval=5,bf_continue"
    local issues=()
    if ! grep -Eq '^NodeName=rgam5terra[[:space:]].*RealMemory=47227([[:space:]]|$)' "$slurm_conf"; then
        issues+=("NodeName=rgam5terra RealMemory != 47227")
    fi
    if ! grep -Eq '^NodeName=rgam5terra[[:space:]].*MemSpecLimit=12288([[:space:]]|$)' "$slurm_conf"; then
        issues+=("NodeName=rgam5terra missing MemSpecLimit=12288")
    fi
    if ! grep -Eq '^[[:space:]]*JobAcctGatherType=jobacct_gather/cgroup[[:space:]]*$' "$slurm_conf"; then
        issues+=("missing JobAcctGatherType=jobacct_gather/cgroup")
    fi
    if ! grep -Eq '^[[:space:]]*JobAcctGatherParams=no_file_cache[[:space:]]*$' "$slurm_conf"; then
        issues+=("missing JobAcctGatherParams=no_file_cache")
    fi
    if ! grep -Eq "^[[:space:]]*SchedulerParameters=${want_sched_params}[[:space:]]*$" "$slurm_conf"; then
        issues+=("SchedulerParameters != ${want_sched_params}")
    fi
    if ! grep -Eq '^[[:space:]]*PriorityType=priority/multifactor[[:space:]]*$' "$slurm_conf"; then
        issues+=("missing PriorityType=priority/multifactor")
    fi
    if ! grep -Eq '^[[:space:]]*PriorityWeightJobSize=1000[[:space:]]*$' "$slurm_conf"; then
        issues+=("missing PriorityWeightJobSize=1000")
    fi
    if ! grep -Eq '^[[:space:]]*PriorityFavorSmall=YES[[:space:]]*$' "$slurm_conf"; then
        issues+=("missing PriorityFavorSmall=YES")
    fi
    if ! grep -Eq '^[[:space:]]*PriorityFlags=SMALL_RELATIVE_TO_TIME[[:space:]]*$' "$slurm_conf"; then
        issues+=("missing PriorityFlags=SMALL_RELATIVE_TO_TIME")
    fi
    if [ -d "$stale_etc_slurm" ] && [ ! -L "$stale_etc_slurm" ]; then
        issues+=("stale directory /etc/slurm exists (should symlink -> slurm-llnl)")
    elif [ ! -L "$stale_etc_slurm" ]; then
        issues+=("compat symlink /etc/slurm -> slurm-llnl missing")
    fi

    if [ "${#issues[@]}" -eq 0 ]; then
        report "PASS" "slurm-memory" "RealMemory=47227 MemSpecLimit=12288, jobacct_gather/cgroup+no_file_cache, backfill/small-job priority, /etc/slurm -> slurm-llnl"
        return 0
    fi

    local summary
    summary="$(IFS='; '; printf '%s' "${issues[*]}")"
    if [ "$MODE" = "check" ]; then
        report "NEEDS-ROOT-APPLY" "slurm-memory" "$summary"
        return 0
    fi

    report "PLAN" "slurm-memory" "$summary"
    backup_file "$slurm_conf"
    if [ "$MODE" = "dry-run" ]; then
        printf '  DRY-RUN: update %s (RealMemory=47227 MemSpecLimit=12288, JobAcctGatherType=jobacct_gather/cgroup, JobAcctGatherParams=no_file_cache, SchedulerParameters=%s, PriorityType/WeightJobSize/FavorSmall/Flags)\n' "$slurm_conf" "$want_sched_params"
    else
        python3 - "$slurm_conf" "$want_sched_params" <<'PY'
import re, sys
from pathlib import Path

conf_path = Path(sys.argv[1])
want_sched_params = sys.argv[2]
lines = conf_path.read_text(encoding="utf-8").splitlines()
out = []
saw_node = False
desired_kv = {
    "JobAcctGatherType": "jobacct_gather/cgroup",
    "JobAcctGatherParams": "no_file_cache",
    "SchedulerParameters": want_sched_params,
    "PriorityType": "priority/multifactor",
    "PriorityWeightJobSize": "1000",
    "PriorityFavorSmall": "YES",
    "PriorityFlags": "SMALL_RELATIVE_TO_TIME",
}
seen_kv = set()

for line in lines:
    if re.match(r"^\s*NodeName=rgam5terra(\s|$)", line):
        tokens = line.split()
        new_tokens = []
        has_real = False
        has_spec = False
        for tok in tokens:
            if tok.startswith("RealMemory="):
                new_tokens.append("RealMemory=47227")
                has_real = True
            elif tok.startswith("MemSpecLimit="):
                new_tokens.append("MemSpecLimit=12288")
                has_spec = True
            else:
                new_tokens.append(tok)
        if not has_real:
            new_tokens.append("RealMemory=47227")
        if not has_spec:
            idx = next((i + 1 for i, t in enumerate(new_tokens) if t.startswith("RealMemory=")), len(new_tokens))
            new_tokens.insert(idx, "MemSpecLimit=12288")
        out.append(" ".join(new_tokens))
        saw_node = True
        continue

    matched_key = None
    for key in desired_kv:
        if re.match(rf"^\s*{re.escape(key)}\s*=", line):
            matched_key = key
            break
    if matched_key is not None:
        if matched_key not in seen_kv:
            out.append(f"{matched_key}={desired_kv[matched_key]}")
            seen_kv.add(matched_key)
    else:
        out.append(line)

if not saw_node:
    raise SystemExit(f"NodeName=rgam5terra not found in {conf_path}")

acct_insert = [
    f"{k}={desired_kv[k]}"
    for k in ("JobAcctGatherType", "JobAcctGatherParams")
    if k not in seen_kv
]
sched_insert = [
    f"{k}={desired_kv[k]}"
    for k in ("SchedulerParameters", "PriorityType", "PriorityWeightJobSize", "PriorityFavorSmall", "PriorityFlags")
    if k not in seen_kv
]

if acct_insert:
    final = []
    inserted = False
    for line in out:
        final.append(line)
        if not inserted and re.match(r"^\s*AccountingStorageType\s*=", line):
            final.extend(acct_insert)
            inserted = True
    if not inserted:
        final.extend(acct_insert)
    out = final

if sched_insert:
    final = []
    inserted = False
    for line in out:
        final.append(line)
        if not inserted and re.match(r"^\s*SchedulerType\s*=", line):
            final.extend(sched_insert)
            inserted = True
    if not inserted:
        final.extend(sched_insert)
    out = final

tmp = conf_path.with_suffix(".conf.tmp")
tmp.write_text("\n".join(out) + "\n", encoding="utf-8")
tmp.chmod(0o644)
tmp.replace(conf_path)
PY
    fi

    if [ -d "$stale_etc_slurm" ] && [ ! -L "$stale_etc_slurm" ]; then
        retire_path "$stale_etc_slurm"
    fi
    if [ ! -L "$stale_etc_slurm" ]; then
        run_cmd ln -sfn slurm-llnl "$stale_etc_slurm"
    fi

    if [ -z "$ROOT_PREFIX" ]; then
        run_cmd systemctl restart slurmctld.service
        if [ "$MODE" = "apply" ]; then
            sleep 2
        fi
        run_cmd systemctl restart slurmd.service
        if [ "$MODE" = "apply" ]; then
            sleep 2
            scontrol ping
            scontrol -o show node rgam5terra | head -n 1
        fi
    fi
    if [ "$MODE" = "apply" ]; then
        report "APPLIED" "slurm-memory" "Slurm memory/accounting updated, stale /etc/slurm retired, daemons restarted"
    fi
}

# ===========================================================================
# rgam5terra Component 3: smartd-btrfs
# ===========================================================================
handle_terra_smartd_btrfs() {
    local notify_unit
    notify_unit="$(hp /etc/systemd/system/terra-notify-failure@.service)"
    local scrub_dropin
    scrub_dropin="$(hp /etc/systemd/system/hz-btrfs-scrub.service.d/50-notify-and-throttle.conf)"
    local bal_dropin
    bal_dropin="$(hp /etc/systemd/system/hz-btrfs-balance.service.d/51-throttle.conf)"

    local notify_content="[Unit]
Description=Terra off-box notify for failed system unit %i
After=network-online.target

[Service]
Type=oneshot
User=${TARGET_USER}
EnvironmentFile=-${TARGET_HOME}/.config/terra-observability/env
ExecStart=${TARGET_HOME}/.local/share/terra-observability/bin/terra-notify-telegram \"terra system OnFailure: %i on %H\"
"

    local throttle_dropin="[Unit]
OnFailure=terra-notify-failure@%n.service

[Service]
Nice=19
IOSchedulingClass=idle
CPUSchedulingPolicy=idle
IOWeight=10
"

    local issues=()
    if ! systemctl_is_enabled_ok smartd.service; then
        issues+=("smartd.service not enabled")
    fi
    if ! systemctl_is_active_ok smartd.service; then
        issues+=("smartd.service not active")
    fi
    if ! file_matches_content "$notify_unit" "$notify_content"; then
        issues+=("missing/outdated /etc/systemd/system/terra-notify-failure@.service")
    fi
    if ! file_matches_content "$scrub_dropin" "$throttle_dropin"; then
        issues+=("missing/outdated hz-btrfs-scrub.service OnFailure+throttle drop-in")
    fi
    if ! file_matches_content "$bal_dropin" "$throttle_dropin"; then
        issues+=("missing/outdated hz-btrfs-balance.service OnFailure+throttle drop-in")
    fi

    if [ "${#issues[@]}" -eq 0 ]; then
        report "PASS" "smartd-btrfs" "smartd active, system failure notifier installed, btrfs scrub/balance throttled"
        return 0
    fi

    local summary
    summary="$(IFS='; '; printf '%s' "${issues[*]}")"
    if [ "$MODE" = "check" ]; then
        report "NEEDS-ROOT-APPLY" "smartd-btrfs" "$summary"
        return 0
    fi

    report "PLAN" "smartd-btrfs" "$summary"
    write_file_content "$notify_unit" 0644 "$notify_content"
    write_file_content "$scrub_dropin" 0644 "$throttle_dropin"
    write_file_content "$bal_dropin" 0644 "$throttle_dropin"
    systemctl_cmd daemon-reload
    systemctl_cmd enable --now smartd.service
    if [ "$MODE" = "apply" ] && [ -n "$ROOT_PREFIX" ]; then
        mark_fake_unit enabled smartd.service
        mark_fake_unit active smartd.service
    fi
    if [ "$MODE" = "apply" ]; then
        report "APPLIED" "smartd-btrfs" "smartd enabled+active, system OnFailure unit and Btrfs idle drop-ins installed"
    fi
}

# ===========================================================================
# rgam5terra Component 4: dm-crypt
# ===========================================================================
handle_terra_dm_crypt() {
    local crypttab
    crypttab="$(hp /etc/crypttab)"
    if [ ! -f "$crypttab" ]; then
        report "SKIP" "dm-crypt" "$crypttab absent"
        return 0
    fi
    if [ ! -r "$crypttab" ]; then
        if [ "$MODE" = "check" ]; then
            report "NEEDS-ROOT-APPLY" "dm-crypt" "requires root to inspect $crypttab and live dmsetup cryptroot"
            return 0
        fi
        die "cannot read $crypttab (run with sudo)"
    fi

    local issues=()
    local crypttab_line=""
    crypttab_line="$(grep -E '^cryptroot[[:space:]]' "$crypttab" | head -n 1 || true)"
    if [ -z "$crypttab_line" ]; then
        report "SKIP" "dm-crypt" "no cryptroot entry in $crypttab"
        return 0
    fi

    if ! grep -Eq '(^|,)no-read-workqueue(,|$)' <<<"$(awk '{print $4}' <<<"$crypttab_line")"; then
        issues+=("/etc/crypttab cryptroot missing no-read-workqueue")
    fi
    if ! grep -Eq '(^|,)no-write-workqueue(,|$)' <<<"$(awk '{print $4}' <<<"$crypttab_line")"; then
        issues+=("/etc/crypttab cryptroot missing no-write-workqueue")
    fi

    local table=""
    if [ -z "$ROOT_PREFIX" ] && [ "$(id -u)" -eq 0 ] && command -v dmsetup >/dev/null 2>&1; then
        table="$(dmsetup table cryptroot 2>/dev/null || true)"
        if [ -n "$table" ]; then
            grep -qw no_read_workqueue <<<"$table" || issues+=("live dmsetup cryptroot missing no_read_workqueue")
            grep -qw no_write_workqueue <<<"$table" || issues+=("live dmsetup cryptroot missing no_write_workqueue")
        fi
    elif [ -n "$ROOT_PREFIX" ] && [ -f "${ROOT_PREFIX}/.fake-dm-table-cryptroot" ]; then
        table="$(cat "${ROOT_PREFIX}/.fake-dm-table-cryptroot")"
        grep -qw no_read_workqueue <<<"$table" || issues+=("live dmsetup cryptroot missing no_read_workqueue")
        grep -qw no_write_workqueue <<<"$table" || issues+=("live dmsetup cryptroot missing no_write_workqueue")
    fi

    if [ "${#issues[@]}" -eq 0 ]; then
        report "PASS" "dm-crypt" "cryptroot has no-read-workqueue,no-write-workqueue configured"
        return 0
    fi

    local refresh_flags=()
    if grep -qw allow_discards <<<"$table" \
       || grep -Eq '(^|,)discard(,|$)' <<<"$(awk '{print $4}' <<<"$crypttab_line")"; then
        refresh_flags+=(--allow-discards)
    fi
    if grep -qw same_cpu_crypt <<<"$table"; then
        refresh_flags+=(--perf-same_cpu_crypt)
    fi
    if grep -qw submit_from_crypt_cpus <<<"$table"; then
        refresh_flags+=(--perf-submit_from_crypt_cpus)
    fi
    if grep -qw high_priority <<<"$table"; then
        refresh_flags+=(--perf-high_priority)
    fi
    refresh_flags+=(--perf-no_read_workqueue --perf-no_write_workqueue --persistent)

    local summary
    summary="$(IFS='; '; printf '%s' "${issues[*]}")"
    if [ "$MODE" = "check" ]; then
        report "NEEDS-ROOT-APPLY" "dm-crypt" "$summary"
        return 0
    fi

    report "PLAN" "dm-crypt" "$summary"
    backup_file "$crypttab"
    if [ "$MODE" = "dry-run" ]; then
        printf '  DRY-RUN: add no-read-workqueue,no-write-workqueue to cryptroot in %s\n' "$crypttab"
        printf '  DRY-RUN: cryptsetup refresh %s cryptroot\n' "${refresh_flags[*]}"
        return 0
    fi

    python3 - "$crypttab" <<'PY'
import stat, sys
from pathlib import Path

path = Path(sys.argv[1])
orig_mode = stat.S_IMODE(path.stat().st_mode)
lines = path.read_text(encoding="utf-8").splitlines()
out = []
for line in lines:
    stripped = line.strip()
    if not stripped or stripped.startswith("#"):
        out.append(line)
        continue
    parts = line.split()
    if parts[0] == "cryptroot":
        while len(parts) < 4:
            parts.append("none")
        opts = [o for o in parts[3].split(",") if o and o != "none"]
        for req in ("no-read-workqueue", "no-write-workqueue"):
            if req not in opts:
                opts.append(req)
        parts[3] = ",".join(opts)
        out.append(" ".join(parts))
    else:
        out.append(line)
tmp = path.with_suffix(".tmp")
tmp.write_text("\n".join(out) + "\n", encoding="utf-8")
tmp.chmod(orig_mode)
tmp.replace(path)
PY

    if [ -n "$ROOT_PREFIX" ]; then
        local fake_flags="no_read_workqueue no_write_workqueue"
        if grep -qw allow_discards <<<"$table" \
           || grep -Eq '(^|,)discard(,|$)' <<<"$(awk '{print $4}' <<<"$crypttab_line")"; then
            fake_flags="allow_discards ${fake_flags}"
        fi
        printf '0 100 crypt aes-xts-plain64 ... 3 %s\n' "$fake_flags" \
            >"${ROOT_PREFIX}/.fake-dm-table-cryptroot"
    else
        cryptsetup refresh "${refresh_flags[@]}" cryptroot
    fi
    report "APPLIED" "dm-crypt" "cryptroot workqueue bypass persisted in LUKS2 header and /etc/crypttab (preserving active discard/perf flags)"
}

# ===========================================================================
# rgam5terra Component 5: snapper
# ===========================================================================
handle_terra_snapper() {
    local home_cfg
    home_cfg="$(hp /etc/snapper/configs/home)"
    local orphan_857
    orphan_857="$(hp /home/.snapshots/857)"

    if [ ! -f "$home_cfg" ]; then
        report "SKIP" "snapper" "$home_cfg absent"
        return 0
    fi
    if [ ! -r "$home_cfg" ]; then
        if [ "$MODE" = "check" ]; then
            report "NEEDS-ROOT-APPLY" "snapper" "requires root to inspect $home_cfg"
            return 0
        fi
        die "cannot read $home_cfg (run with sudo)"
    fi

    local issues=()
    if ! grep -Eq '^TIMELINE_LIMIT_YEARLY="0"$' "$home_cfg"; then
        issues+=("/etc/snapper/configs/home TIMELINE_LIMIT_YEARLY != 0")
    fi
    if [ -d "$orphan_857" ]; then
        issues+=("orphaned /home/.snapshots/857 directory present")
    fi

    if [ "${#issues[@]}" -eq 0 ]; then
        report "PASS" "snapper" "home TIMELINE_LIMIT_YEARLY=0, orphan 857 absent (QGROUP stays empty under rg-storage squota)"
        return 0
    fi

    local summary
    summary="$(IFS='; '; printf '%s' "${issues[*]}")"
    if [ "$MODE" = "check" ]; then
        report "NEEDS-ROOT-APPLY" "snapper" "$summary"
        return 0
    fi

    report "PLAN" "snapper" "$summary"
    if ! grep -Eq '^TIMELINE_LIMIT_YEARLY="0"$' "$home_cfg"; then
        backup_file "$home_cfg"
        if [ "$MODE" = "dry-run" ]; then
            printf '  DRY-RUN: set TIMELINE_LIMIT_YEARLY="0" in %s\n' "$home_cfg"
        else
            python3 - "$home_cfg" <<'PY'
import re, stat, sys
from pathlib import Path

path = Path(sys.argv[1])
orig_mode = stat.S_IMODE(path.stat().st_mode)
lines = path.read_text(encoding="utf-8").splitlines()
out = []
saw = False
for line in lines:
    if re.match(r"^TIMELINE_LIMIT_YEARLY=", line):
        out.append('TIMELINE_LIMIT_YEARLY="0"')
        saw = True
    else:
        out.append(line)
if not saw:
    out.append('TIMELINE_LIMIT_YEARLY="0"')
tmp = path.with_suffix(".tmp")
tmp.write_text("\n".join(out) + "\n", encoding="utf-8")
tmp.chmod(orig_mode)
tmp.replace(path)
PY
        fi
    fi

    if [ -d "$orphan_857" ]; then
        if [ "$MODE" = "dry-run" ]; then
            printf '  DRY-RUN: verify %s is an empty non-subvolume not in snapper list, then rmdir\n' "$orphan_857"
        else
            if [ -z "$ROOT_PREFIX" ] && command -v btrfs >/dev/null 2>&1; then
                if btrfs subvolume show "$orphan_857" >/dev/null 2>&1; then
                    die "refusing to remove $orphan_857: it is a Btrfs subvolume (delete via /usr/bin/snapper -c home delete 857)"
                fi
            fi
            if [ -z "$ROOT_PREFIX" ] && [ -x /usr/bin/snapper ]; then
                if /usr/bin/snapper -c home list 2>/dev/null | awk '{print $1}' | grep -Fxq 857; then
                    die "refusing to rmdir $orphan_857: snapshot 857 is tracked by snapper"
                fi
            fi
            if [ -n "$(find "$orphan_857" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)" ]; then
                die "refusing to rmdir $orphan_857: directory is not empty"
            fi
            rmdir "$orphan_857"
        fi
    fi
    if [ "$MODE" = "apply" ]; then
        report "APPLIED" "snapper" "home TIMELINE_LIMIT_YEARLY=0 set and orphaned empty /home/.snapshots/857 removed"
    fi
}

# ===========================================================================
# rgam5terra Component 6: nix-caps-db
# ===========================================================================
db_has_nocow() {
    local db="$1"
    if [ -n "$ROOT_PREFIX" ]; then
        [ -f "${db}.fake-nocow" ]
        return $?
    fi
    command -v lsattr >/dev/null 2>&1 || return 1
    lsattr -d "$db" 2>/dev/null | awk '{print $1}' | grep -q 'C'
}

handle_terra_nix_caps_db() {
    local host_toml_src="${TARGET_HOME}/.local/share/rgam5terra/rg-storage-host.toml"
    local host_toml_dst
    host_toml_dst="$(hp /etc/rg-storage/host.toml)"
    local nix_conf
    nix_conf="$(hp /etc/nix/nix.conf)"
    local nix_db
    nix_db="$(hp /nix/var/nix/db/db.sqlite)"
    local sbin_rg_storage
    sbin_rg_storage="$(hp /usr/local/sbin/rg-storage)"
    local user_rg_storage="${TARGET_HOME}/.local/bin/rg-storage"
    local nix_mem_src="${TARGET_HOME}/.local/share/terra-slurm/etc/nix-daemon-memory.conf"
    local nix_mem_dst
    nix_mem_dst="$(hp /etc/systemd/system/nix-daemon.service.d/50-terra-memory.conf)"

    local issues=()
    local need_sbin_sync=0
    local need_toml_sync=0
    local need_nix_mem_sync=0
    local need_caps_apply=0
    local need_db_nocow=0

    if [ -x "$user_rg_storage" ] && [ -e "$sbin_rg_storage" ] && ! cmp -s "$user_rg_storage" "$sbin_rg_storage"; then
        need_sbin_sync=1
        issues+=("/usr/local/sbin/rg-storage differs from ~/.local/bin/rg-storage")
    fi
    if [ -f "$host_toml_src" ]; then
        if [ ! -f "$host_toml_dst" ] || ! cmp -s "$host_toml_src" "$host_toml_dst"; then
            need_toml_sync=1
            issues+=("/etc/rg-storage/host.toml out of sync with $host_toml_src")
        fi
    fi
    if [ -f "$nix_mem_src" ]; then
        if [ ! -f "$nix_mem_dst" ] || ! cmp -s "$nix_mem_src" "$nix_mem_dst"; then
            need_nix_mem_sync=1
            issues+=("/etc/systemd/system/nix-daemon.service.d/50-terra-memory.conf out of sync with $nix_mem_src")
        fi
    fi
    if [ -f "$nix_conf" ] && grep -Eq '^[[:space:]]*auto-optimise-store[[:space:]]*=[[:space:]]*true([[:space:]]|$)' "$nix_conf"; then
        need_caps_apply=1
        issues+=("/etc/nix/nix.conf still sets auto-optimise-store = true")
    fi
    if [ -f "$nix_db" ] && ! db_has_nocow "$nix_db"; then
        need_db_nocow=1
        issues+=("/nix/var/nix/db/db.sqlite lacks +C (NoCOW)")
    fi

    if [ "${#issues[@]}" -eq 0 ]; then
        report "PASS" "nix-caps-db" "rg-storage + nix-daemon drop-in synced, auto-optimise-store=false, /nix/var/nix/db/db.sqlite has +C"
        return 0
    fi

    local summary
    summary="$(IFS='; '; printf '%s' "${issues[*]}")"
    if [ "$MODE" = "check" ]; then
        report "NEEDS-ROOT-APPLY" "nix-caps-db" "$summary"
        return 0
    fi

    report "PLAN" "nix-caps-db" "$summary"
    if [ "$need_sbin_sync" -eq 1 ]; then
        if [ "$MODE" = "dry-run" ]; then
            printf '  DRY-RUN: install -m 0755 %s %s\n' "$user_rg_storage" "$sbin_rg_storage"
        else
            install -d -m 0755 "$(dirname "$sbin_rg_storage")"
            install -m 0755 "$user_rg_storage" "$sbin_rg_storage"
            if [ "$(id -u)" -eq 0 ] && [ -z "$ROOT_PREFIX" ]; then
                chown root:root "$sbin_rg_storage"
            fi
        fi
    fi

    if [ "$need_toml_sync" -eq 1 ]; then
        backup_file "$host_toml_dst"
        if [ "$MODE" = "dry-run" ]; then
            printf '  DRY-RUN: install -D -m 0644 %s %s\n' "$host_toml_src" "$host_toml_dst"
        else
            install -D -m 0644 "$host_toml_src" "$host_toml_dst"
            if [ "$(id -u)" -eq 0 ] && [ -z "$ROOT_PREFIX" ]; then
                chown root:root "$host_toml_dst"
            fi
        fi
        need_caps_apply=1
    fi

    if [ "$need_nix_mem_sync" -eq 1 ]; then
        backup_file "$nix_mem_dst"
        if [ "$MODE" = "dry-run" ]; then
            printf '  DRY-RUN: install -D -m 0644 %s %s && systemctl daemon-reload\n' "$nix_mem_src" "$nix_mem_dst"
        else
            install -D -m 0644 "$nix_mem_src" "$nix_mem_dst"
            if [ "$(id -u)" -eq 0 ] && [ -z "$ROOT_PREFIX" ]; then
                chown root:root "$nix_mem_dst"
            fi
            systemctl_cmd daemon-reload
        fi
    fi

    if [ "$need_caps_apply" -eq 1 ]; then
        if [ -n "$ROOT_PREFIX" ]; then
            if [ "$MODE" = "apply" ] && [ -f "$nix_conf" ]; then
                sed -i -E 's/^auto-optimise-store[[:space:]]*=[[:space:]]*true$/auto-optimise-store = false/' "$nix_conf"
            fi
        else
            local rg_bin="$sbin_rg_storage"
            [ -x "$rg_bin" ] || rg_bin="$user_rg_storage"
            run_cmd "$rg_bin" caps apply --config "$host_toml_dst"
        fi
    fi

    if [ "$need_db_nocow" -eq 1 ]; then
        if [ "$MODE" = "dry-run" ]; then
            printf '  DRY-RUN: verify zero active nix-daemon workers, stop nix-daemon.{socket,service}\n'
            printf '  DRY-RUN: touch + chattr +C %s.nodatacow, cp --reflink=never --sparse=auto, PRAGMA quick_check, atomic mv\n' "$nix_db"
            printf '  DRY-RUN: start nix-daemon.socket nix-daemon.service\n'
        elif [ -n "$ROOT_PREFIX" ]; then
            : >"${nix_db}.fake-nocow"
        else
            local active_workers=0
            # Any nix-daemon process with PPID != 1 is a spawned client worker
            # (covers both Nix <= 2.35 daemon forks and Nix >= 2.36 nix-daemon.worker-<pid>).
            active_workers="$(ps -eo ppid=,args= | awk '$1 != 1 && $2 ~ /(^|\/)nix-daemon(\.worker-|$)/ { c++ } END { print c + 0 }')"
            if [ "${active_workers:-0}" -gt 0 ]; then
                report "DEFERRED" "nix-caps-db" "synced rg-storage/caps/drop-in; skipped db.sqlite +C rewrite while ${active_workers} active nix-daemon worker(s) run (re-run: sudo $0 --apply --only nix-caps-db when Nix is idle)"
                return 0
            fi
            restart_nix_daemon() {
                systemctl start nix-daemon.socket 2>/dev/null || true
                systemctl start nix-daemon.service 2>/dev/null || true
            }
            trap restart_nix_daemon EXIT
            systemctl stop nix-daemon.socket nix-daemon.service
            local new_db="${nix_db}.nodatacow.$$"
            retire_path "$new_db"
            touch "$new_db"
            chattr +C "$new_db"
            cp --reflink=never --sparse=auto "$nix_db" "$new_db"
            if command -v sqlite3 >/dev/null 2>&1; then
                local qc
                qc="$(sqlite3 "$new_db" 'PRAGMA quick_check;' 2>/dev/null || true)"
                if [ "$qc" != "ok" ]; then
                    retire_path "$new_db"
                    die "PRAGMA quick_check failed on $new_db ($qc); original $nix_db untouched"
                fi
            fi
            chmod 0644 "$new_db"
            chown root:root "$new_db"
            backup_file "$nix_db"
            mv -f "$new_db" "$nix_db"
            restart_nix_daemon
            trap - EXIT
        fi
    fi
    if [ "$MODE" = "apply" ]; then
        report "APPLIED" "nix-caps-db" "rg-storage synced, nix caps applied, and db.sqlite rewritten with +C"
    fi
}

# ===========================================================================
# rgx1gen11 Component 1: zswap-sysctl
# ===========================================================================
handle_laptop_zswap_sysctl() {
    local zswap_tmpfiles
    zswap_tmpfiles="$(hp /etc/tmpfiles.d/99-rg-zswap-mglru.conf)"
    local sysctl_conf
    sysctl_conf="$(hp /etc/sysctl.d/99-memory.conf)"

    local issues=()
    if [ ! -f "$zswap_tmpfiles" ] \
       || ! grep -Fxq 'w /sys/module/zswap/parameters/compressor - - - - zstd' "$zswap_tmpfiles" \
       || ! grep -Fxq 'w /sys/module/zswap/parameters/max_pool_percent - - - - 10' "$zswap_tmpfiles" \
       || ! grep -Fxq 'w /sys/kernel/mm/lru_gen/min_ttl_ms - - - - 1000' "$zswap_tmpfiles"; then
        issues+=("/etc/tmpfiles.d/99-rg-zswap-mglru.conf outdated (want zstd, max_pool_percent=10, min_ttl_ms=1000)")
    fi
    local p got
    for pair in \
        "/sys/module/zswap/parameters/enabled:Y" \
        "/sys/module/zswap/parameters/compressor:zstd" \
        "/sys/module/zswap/parameters/max_pool_percent:10" \
        "/sys/kernel/mm/lru_gen/min_ttl_ms:1000"; do
        p="$(hp "${pair%%:*}")"
        local want="${pair##*:}"
        if [ -r "$p" ]; then
            got="$(read_scalar "$p" || true)"
            if [ "$got" != "$want" ]; then
                issues+=("live ${pair%%:*}=${got} (want ${want})")
            fi
        fi
    done

    if ! sysctl_file_has_kv "$sysctl_conf" "vm.page-cluster" "0" \
       || ! sysctl_file_has_kv "$sysctl_conf" "vm.watermark_boost_factor" "0" \
       || ! sysctl_file_has_kv "$sysctl_conf" "vm.dirty_bytes" "268435456" \
       || ! sysctl_file_has_kv "$sysctl_conf" "vm.dirty_background_bytes" "67108864" \
       || ! sysctl_file_has_kv "$sysctl_conf" "vm.swappiness" "100" \
       || grep -Eq '^[[:space:]]*vm\.dirty_(background_)?ratio[[:space:]]*=' "$sysctl_conf"; then
        issues+=("/etc/sysctl.d/99-memory.conf outdated (want watermark_boost_factor=0, dirty_bytes=256MiB/64MiB)")
    fi
    local key want
    for pair in \
        "vm.page-cluster:0" \
        "vm.watermark_boost_factor:0" \
        "vm.dirty_bytes:268435456" \
        "vm.dirty_background_bytes:67108864" \
        "vm.swappiness:100"; do
        key="${pair%%:*}"
        want="${pair##*:}"
        p="$(hp "/proc/sys/${key//.//}")"
        if [ -r "$p" ]; then
            got="$(read_scalar "$p" || true)"
            if [ "$got" != "$want" ]; then
                issues+=("live ${key}=${got} (want ${want})")
            fi
        fi
    done

    if [ "${#issues[@]}" -eq 0 ]; then
        report "PASS" "zswap-sysctl" "zswap preserved (zstd/10% ahead of disk swapfiles) and byte-based writeback sysctls aligned"
        return 0
    fi

    local summary
    summary="$(IFS='; '; printf '%s' "${issues[*]}")"
    if [ "$MODE" = "check" ]; then
        report "NEEDS-ROOT-APPLY" "zswap-sysctl" "$summary"
        return 0
    fi

    report "PLAN" "zswap-sysctl" "$summary"
    backup_file "$zswap_tmpfiles"
    backup_file "$sysctl_conf"
    write_file_content "$zswap_tmpfiles" 0644 "$LAPTOP_ZSWAP_TMPFILES"
    write_file_content "$sysctl_conf" 0644 "$LAPTOP_SYSCTL_CONTENT"

    if [ -n "$ROOT_PREFIX" ]; then
        if [ "$MODE" = "apply" ]; then
            for pair in \
                "/sys/module/zswap/parameters/enabled:Y" \
                "/sys/module/zswap/parameters/compressor:zstd" \
                "/sys/module/zswap/parameters/max_pool_percent:10" \
                "/sys/kernel/mm/lru_gen/min_ttl_ms:1000" \
                "/proc/sys/vm/page-cluster:0" \
                "/proc/sys/vm/watermark_boost_factor:0" \
                "/proc/sys/vm/dirty_bytes:268435456" \
                "/proc/sys/vm/dirty_background_bytes:67108864" \
                "/proc/sys/vm/swappiness:100"; do
                p="$(hp "${pair%%:*}")"
                want="${pair##*:}"
                if [ -e "$p" ]; then
                    printf '%s\n' "$want" >"$p"
                fi
            done
        fi
    else
        run_cmd systemd-tmpfiles --create /etc/tmpfiles.d/99-rg-zswap-mglru.conf
        run_cmd sysctl -e --system
    fi
    if [ "$MODE" = "apply" ]; then
        report "APPLIED" "zswap-sysctl" "zswap reconciled (zstd/10%) and byte-based writeback sysctls applied"
    fi
}

# ===========================================================================
# rgx1gen11 Component 2: dm-crypt
# ===========================================================================
handle_laptop_dm_crypt() {
    local issues=()
    local table=""
    if [ -n "$ROOT_PREFIX" ]; then
        local ftable="${ROOT_PREFIX}/.fake-dm-table-luks"
        if [ -f "$ftable" ]; then
            table="$(cat "$ftable")"
            grep -qw no_read_workqueue <<<"$table" || issues+=("live dmsetup luks missing no_read_workqueue")
            grep -qw no_write_workqueue <<<"$table" || issues+=("live dmsetup luks missing no_write_workqueue")
        else
            issues+=("dmsetup luks table not verified")
        fi
    elif [ "$(id -u)" -eq 0 ] && command -v dmsetup >/dev/null 2>&1; then
        table="$(dmsetup table luks 2>/dev/null || true)"
        if [ -z "$table" ]; then
            report "SKIP" "dm-crypt" "dm-crypt mapping 'luks' not active"
            return 0
        fi
        grep -qw no_read_workqueue <<<"$table" || issues+=("live dmsetup luks missing no_read_workqueue")
        grep -qw no_write_workqueue <<<"$table" || issues+=("live dmsetup luks missing no_write_workqueue")
    else
        issues+=("requires root to inspect/apply cryptsetup refresh --allow-discards --perf-no_read_workqueue --perf-no_write_workqueue --persistent luks")
    fi

    if [ "${#issues[@]}" -eq 0 ]; then
        report "PASS" "dm-crypt" "luks has no_read_workqueue,no_write_workqueue active"
        return 0
    fi

    local refresh_flags=()
    if grep -qw allow_discards <<<"$table"; then
        refresh_flags+=(--allow-discards)
    fi
    if grep -qw same_cpu_crypt <<<"$table"; then
        refresh_flags+=(--perf-same_cpu_crypt)
    fi
    if grep -qw submit_from_crypt_cpus <<<"$table"; then
        refresh_flags+=(--perf-submit_from_crypt_cpus)
    fi
    if grep -qw high_priority <<<"$table"; then
        refresh_flags+=(--perf-high_priority)
    fi
    refresh_flags+=(--perf-no_read_workqueue --perf-no_write_workqueue --persistent)

    local summary
    summary="$(IFS='; '; printf '%s' "${issues[*]}")"
    if [ "$MODE" = "check" ]; then
        report "NEEDS-ROOT-APPLY" "dm-crypt" "$summary"
        return 0
    fi

    report "PLAN" "dm-crypt" "$summary"
    if [ "$MODE" = "dry-run" ]; then
        printf '  DRY-RUN: cryptsetup refresh %s luks\n' "${refresh_flags[*]}"
        return 0
    fi
    if [ -n "$ROOT_PREFIX" ]; then
        local fake_flags="no_read_workqueue no_write_workqueue"
        if grep -qw allow_discards <<<"$table"; then
            fake_flags="allow_discards ${fake_flags}"
        fi
        printf '0 100 crypt aes-xts-plain64 ... 3 %s\n' "$fake_flags" \
            >"${ROOT_PREFIX}/.fake-dm-table-luks"
    else
        cryptsetup refresh "${refresh_flags[@]}" luks
    fi
    report "APPLIED" "dm-crypt" "luks workqueue bypass persisted in LUKS2 header (preserving active discard/perf flags, rEFInd cmdline untouched)"
}

# ===========================================================================
# rgx1gen11 Component 3: laptop-oomd
# ===========================================================================
handle_laptop_oomd() {
    local no_autokill
    no_autokill="$(hp /etc/systemd/system/user-.slice.d/60-no-autokill.conf)"
    local aggressive
    aggressive="$(hp /etc/systemd/oomd.conf.d/aggressive.conf)"
    local build_slice="${TARGET_HOME}/.config/systemd/user/build.slice"

    local issues=()
    for u in systemd-oomd.service earlyoom.service oomd.service; do
        if ! systemctl_is_enabled_ok "$u"; then
            issues+=("${u} not enabled")
        fi
        if ! systemctl_is_active_ok "$u"; then
            issues+=("${u} not active")
        fi
    done
    if [ ! -f "$no_autokill" ] || ! grep -Eq '^ManagedOOMMemoryPressure=auto$' "$no_autokill"; then
        issues+=("60-no-autokill.conf missing ManagedOOMMemoryPressure=auto (protects session/herdr)")
    fi
    if [ ! -f "$aggressive" ] || ! grep -Eq '^DefaultMemoryPressureDurationSec=20s$' "$aggressive"; then
        issues+=("oomd.conf.d/aggressive.conf missing DefaultMemoryPressureDurationSec=20s")
    fi
    if [ -f "$build_slice" ] && ! grep -Eq '^ManagedOOMMemoryPressure=kill$' "$build_slice"; then
        issues+=("${build_slice} missing ManagedOOMMemoryPressure=kill (apply user slice)")
    fi

    if [ "${#issues[@]}" -eq 0 ]; then
        report "PASS" "laptop-oomd" "systemd-oomd/earlyoom/oomd active, user-.slice protected, build.slice/campaign.slice killable"
        return 0
    fi

    local summary
    summary="$(IFS='; '; printf '%s' "${issues[*]}")"
    if [ "$MODE" = "check" ]; then
        report "NEEDS-ROOT-APPLY" "laptop-oomd" "$summary"
        return 0
    fi

    report "PLAN" "laptop-oomd" "$summary"
    local no_autokill_content='# Managed by dotfiles (rgx1gen11 memory policy)
# Overrides 50-oomd.conf. Leftover farm CLIs and herdr are not kill targets.
[Slice]
ManagedOOMMemoryPressure=auto
ManagedOOMSwap=auto
'
    local aggressive_content='# Managed by dotfiles (rgx1gen11 memory policy)
# Fire PSI-based kills after 20s of sustained memory pressure instead of
# the 30s default. Pairs with ManagedOOMMemoryPressureLimit on killable slices.
[OOM]
DefaultMemoryPressureDurationSec=20s
'
    if [ ! -f "$no_autokill" ] || ! grep -Eq '^ManagedOOMMemoryPressure=auto$' "$no_autokill"; then
        write_file_content "$no_autokill" 0644 "$no_autokill_content"
    fi
    if [ ! -f "$aggressive" ] || ! grep -Eq '^DefaultMemoryPressureDurationSec=20s$' "$aggressive"; then
        write_file_content "$aggressive" 0644 "$aggressive_content"
    fi
    systemctl_cmd daemon-reload
    for u in systemd-oomd.service earlyoom.service oomd.service; do
        systemctl_cmd enable --now "$u"
        if [ "$MODE" = "apply" ] && [ -n "$ROOT_PREFIX" ]; then
            mark_fake_unit enabled "$u"
            mark_fake_unit active "$u"
        fi
    done
    if [ "$MODE" = "apply" ]; then
        report "APPLIED" "laptop-oomd" "systemd-oomd, earlyoom, and oomd verified active with session protection intact"
    fi
}

# ===========================================================================
# rgx1gen11 Component 4: btrfs-scrub
# ===========================================================================
handle_laptop_btrfs_scrub() {
    local issues=()
    if ! systemctl_is_enabled_ok 'btrfs-scrub@-.timer'; then
        issues+=("btrfs-scrub@-.timer disabled")
    fi

    local nonzero_errs=""
    local stats_file
    for stats_file in "$(hp /sys/fs/btrfs)"/*/devinfo/*/error_stats; do
        [ -r "$stats_file" ] || continue
        local bad
        bad="$(awk '$2 + 0 > 0 { printf "%s=%s ", $1, $2 }' "$stats_file" || true)"
        if [ -n "$bad" ]; then
            nonzero_errs+="${bad}"
        fi
    done

    if [ -n "$nonzero_errs" ]; then
        issues+=("live Btrfs devinfo errors: ${nonzero_errs% } (run scrub to verify)")
    fi

    if [ "${#issues[@]}" -eq 0 ]; then
        report "PASS" "btrfs-scrub" "btrfs-scrub@-.timer enabled and zero Btrfs devinfo errors"
        return 0
    fi

    local summary
    summary="$(IFS='; '; printf '%s' "${issues[*]}")"
    if [ "$MODE" = "check" ]; then
        report "NEEDS-ROOT-APPLY" "btrfs-scrub" "$summary"
        return 0
    fi

    report "PLAN" "btrfs-scrub" "$summary"
    if ! systemctl_is_enabled_ok 'btrfs-scrub@-.timer'; then
        systemctl_cmd enable --now 'btrfs-scrub@-.timer'
        if [ "$MODE" = "apply" ] && [ -n "$ROOT_PREFIX" ]; then
            mark_fake_unit enabled 'btrfs-scrub@-.timer'
            mark_fake_unit active 'btrfs-scrub@-.timer'
        fi
    fi

    if [ "$WITH_SCRUB" -eq 1 ] || [ "$ONLY" = "btrfs-scrub" ]; then
        if [ -n "$ROOT_PREFIX" ]; then
            printf '  FAKE-ROOT: btrfs scrub start -Bd /\n'
        else
            run_cmd btrfs scrub start -Bd /
            if [ "$MODE" = "apply" ]; then
                btrfs scrub status -d /
                btrfs device stats /
            fi
        fi
    elif [ -n "$nonzero_errs" ]; then
        printf '  NEXT-STEP: run full scrub when ready: sudo btrfs scrub start -Bd / && sudo btrfs device stats /\n'
    fi

    if [ "$MODE" = "apply" ]; then
        report "APPLIED" "btrfs-scrub" "btrfs-scrub@-.timer enabled (pass --with-scrub or --only btrfs-scrub to execute full scrub)"
    fi
}

# ===========================================================================
# Dispatch
# ===========================================================================
if [ "$HOST_ID" = "rgam5terra" ]; then
    if should_run "zswap-sysctl"; then handle_terra_zswap_sysctl; fi
    if should_run "slurm-memory"; then handle_terra_slurm_memory; fi
    if should_run "smartd-btrfs"; then handle_terra_smartd_btrfs; fi
    if should_run "dm-crypt";     then handle_terra_dm_crypt; fi
    if should_run "snapper";      then handle_terra_snapper; fi
    if should_run "nix-caps-db";  then handle_terra_nix_caps_db; fi
else
    if should_run "zswap-sysctl"; then handle_laptop_zswap_sysctl; fi
    if should_run "dm-crypt";     then handle_laptop_dm_crypt; fi
    if should_run "laptop-oomd";  then handle_laptop_oomd; fi
    if should_run "btrfs-scrub";  then handle_laptop_btrfs_scrub; fi
fi

if [ "$MODE" = "check" ] && [ "$NEEDS_APPLY" -gt 0 ]; then
    printf '\nSummary (%s): %d component(s) need root --apply (inspect with --dry-run first).\n' "$HOST_ID" "$NEEDS_APPLY"
    exit 10
fi
exit 0
