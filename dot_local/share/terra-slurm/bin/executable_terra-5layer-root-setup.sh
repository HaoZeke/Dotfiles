#!/usr/bin/env bash
# Auditable, idempotent root installer for the 5-layer SOTA CI/Slurm/cache/
# provenance architecture. Never overwrites live Slurm tuning or secrets.
#
# Usage:
#   terra-5layer-root-setup.sh --check [--user USER] [--laptop-journald]
#   terra-5layer-root-setup.sh --dry-run [--user USER] [--only COMP] [--laptop-journald]
#   sudo terra-5layer-root-setup.sh --apply [--user USER] [--only COMP] [--laptop-journald]
#
# Build-host components (--only accepts one of):
#   slurm-hooks      Install /etc/slurm-llnl/rg-slurm-{prolog,epilog}.sh and
#                    idempotently insert Prolog=/Epilog= lines into live
#                    /etc/slurm-llnl/slurm.conf (preserving RealMemory,
#                    OverSubscribe, SchedulerParameters), then scontrol reconfigure.
#   rfc9162-signer   Provision separate-UID rfc9162-signer system account,
#                    install /usr/local/bin/{rg-rfc9162-signerd,rfc9162-sidecar},
#                    copy mode-0400 signing key into /etc/rg-rfc9162-signer/host.pem,
#                    add build user to rfc9162-signer group, enable
#                    rg-rfc9162-signer.service (/run/rg-rfc9162-signer/signer.sock).
#   btrfs-subvols    Enable simple Btrfs quotas and migrate system paths via
#                    rg-storage (/var/lib/systemd/coredump +C 2GiB, /tmp +C 32GiB,
#                    /var/cache/ccache CoW no-+C 56GiB), sync /usr/local/sbin/{rg-storage,rtrash},
#                    then audit.
#   nix-hook         Reconcile /etc/rg-storage/host.toml and apply rg-storage
#                    caps so /etc/nix/nix.conf stays single-writer and bare
#                    system nix-gc.timer is masked in favor of rg-nix-gc-safe.timer.
#   slurm-node-gate  Install /usr/local/sbin/rg-terra-node-gate and a narrow
#                    sudoers rule allowing rg-terra-slurm-reaper to DRAIN and
#                    RESUME the node ONLY with reason "heavy work outside Slurm:".
#   slurm-brake      Persist /etc/systemd/system/slurmstepd.scope.d/50-share-processors.conf
#                    (MemoryHigh=36864M) when RealMemory=53248 overcommit is enabled.
#
# Workstation component (--laptop-journald):
#   laptop-journald  Install /etc/systemd/journald.conf.d/95-rg-size-cap.conf
#                    (SystemMaxUse=512M, SystemKeepFree=4G, MaxRetentionSec=14day),
#                    reload systemd-journald, and vacuum to 512M.
set -euo pipefail

MODE="check"
ONLY="all"
LAPTOP_JOURNALD=0
TARGET_USER="${SUDO_USER:-$(id -un)}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SHARE_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"

usage() {
    sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
    printf 'terra-5layer-root-setup: %s\n' "$*" >&2
    exit 1
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --check) MODE="check"; shift ;;
        --dry-run) MODE="dry-run"; shift ;;
        --apply) MODE="apply"; shift ;;
        --only) ONLY="$2"; shift 2 ;;
        --user) TARGET_USER="$2"; shift 2 ;;
        --laptop-journald) LAPTOP_JOURNALD=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done

if [ "$MODE" = "apply" ] && [ "$(id -u)" -ne 0 ]; then
    die "--apply must be run as root (review first with --check / --dry-run, then run with sudo)"
fi

TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6 || true)"
TARGET_UID="$(getent passwd "$TARGET_USER" | cut -d: -f3 || true)"
[ -n "$TARGET_HOME" ] && [ -d "$TARGET_HOME" ] || die "cannot resolve home directory for user $TARGET_USER"

SLURM_CONF="/etc/slurm-llnl/slurm.conf"
PROLOG_SRC="$SHARE_DIR/etc/rg-slurm-prolog.sh"
EPILOG_SRC="$SHARE_DIR/etc/rg-slurm-epilog.sh"
JOB_SUBMIT_SRC="$SHARE_DIR/etc/job_submit.lua"
PROLOG_DST="/etc/slurm-llnl/rg-slurm-prolog.sh"
EPILOG_DST="/etc/slurm-llnl/rg-slurm-epilog.sh"
JOB_SUBMIT_DST="/etc/slurm-llnl/job_submit.lua"
NIX_MEM_SRC="$SHARE_DIR/etc/nix-daemon-memory.conf"
NIX_MEM_DST="/etc/systemd/system/nix-daemon.service.d/50-terra-memory.conf"

SIGNER_USER="rfc9162-signer"
SIGNER_GROUP="rfc9162-signer"
SIGNER_KEY_DIR="/etc/rg-rfc9162-signer"
SIGNER_KEY="$SIGNER_KEY_DIR/host.pem"
SIGNER_CRED="$SIGNER_KEY_DIR/host.pem.cred"
SIGNER_PUB="$SIGNER_KEY_DIR/host.pub"
SIGNER_UNIT="/etc/systemd/system/rg-rfc9162-signer.service"

JOURNALD_DROPIN="/etc/systemd/journald.conf.d/95-rg-size-cap.conf"

NEEDS_APPLY=0

report() {
    local status="$1" comp="$2" msg="$3"
    printf '[%-16s] %-16s %s\n' "$status" "$comp" "$msg"
    if [ "$status" = "NEEDS-ROOT-APPLY" ]; then
        NEEDS_APPLY=$((NEEDS_APPLY + 1))
    fi
}

run_cmd() {
    if [ "$MODE" = "dry-run" ]; then
        printf '  DRY-RUN: %s\n' "$*"
    else
        "$@"
    fi
}

should_run() {
    [ "$ONLY" = "all" ] || [ "$ONLY" = "$1" ]
}

# ---------------------------------------------------------------------------
# Component 1: slurm-hooks
# ---------------------------------------------------------------------------
handle_slurm_hooks() {
    [ -f "$SLURM_CONF" ] || { report "SKIP" "slurm-hooks" "$SLURM_CONF absent on this host"; return 0; }
    [ -f "$PROLOG_SRC" ] || die "missing template $PROLOG_SRC"
    [ -f "$EPILOG_SRC" ] || die "missing template $EPILOG_SRC"
    [ -f "$JOB_SUBMIT_SRC" ] || die "missing template $JOB_SUBMIT_SRC"

    local prolog_ok=0 epilog_ok=0 submit_ok=0 conf_ok=0
    [ -x "$PROLOG_DST" ] && cmp -s "$PROLOG_SRC" "$PROLOG_DST" && prolog_ok=1
    [ -x "$EPILOG_DST" ] && cmp -s "$EPILOG_SRC" "$EPILOG_DST" && epilog_ok=1
    [ -f "$JOB_SUBMIT_DST" ] && cmp -s "$JOB_SUBMIT_SRC" "$JOB_SUBMIT_DST" && submit_ok=1
    if grep -Eq "^[[:space:]]*Prolog=${PROLOG_DST}[[:space:]]*$" "$SLURM_CONF" \
       && grep -Eq "^[[:space:]]*Epilog=${EPILOG_DST}[[:space:]]*$" "$SLURM_CONF" \
       && grep -Eq "^[[:space:]]*JobSubmitPlugins=lua[[:space:]]*$" "$SLURM_CONF"; then
        conf_ok=1
    fi

    if [ "$prolog_ok" -eq 1 ] && [ "$epilog_ok" -eq 1 ] && [ "$submit_ok" -eq 1 ] && [ "$conf_ok" -eq 1 ]; then
        report "PASS" "slurm-hooks" "Prolog/Epilog/job_submit.lua installed and wired in $SLURM_CONF"
        return 0
    fi

    if [ "$MODE" = "check" ]; then
        report "NEEDS-ROOT-APPLY" "slurm-hooks" "install $PROLOG_DST, $EPILOG_DST, $JOB_SUBMIT_DST and wire Prolog/Epilog/JobSubmitPlugins=lua into $SLURM_CONF (preserving live tuning)"
        return 0
    fi

    report "PLAN" "slurm-hooks" "install Prolog/Epilog/job_submit.lua and update $SLURM_CONF without modifying RealMemory/OverSubscribe"
    run_cmd install -m 0755 -o root -g root "$PROLOG_SRC" "$PROLOG_DST"
    run_cmd install -m 0755 -o root -g root "$EPILOG_SRC" "$EPILOG_DST"
    run_cmd install -m 0644 -o root -g root "$JOB_SUBMIT_SRC" "$JOB_SUBMIT_DST"

    if [ "$conf_ok" -eq 0 ]; then
        local bak="${SLURM_CONF}.bak.$(date -u +%Y%m%dT%H%M%SZ)"
        if [ "$MODE" = "dry-run" ]; then
            printf '  DRY-RUN: cp -a %s %s\n' "$SLURM_CONF" "$bak"
            printf '  DRY-RUN: set Prolog=%s, Epilog=%s, JobSubmitPlugins=lua in %s\n' "$PROLOG_DST" "$EPILOG_DST" "$SLURM_CONF"
            printf '  DRY-RUN: scontrol reconfigure\n'
        else
            cp -a "$SLURM_CONF" "$bak"
            python3 - "$SLURM_CONF" "$PROLOG_DST" "$EPILOG_DST" <<'PY'
import re, sys
from pathlib import Path

conf_path = Path(sys.argv[1])
prolog = sys.argv[2]
epilog = sys.argv[3]
lines = conf_path.read_text(encoding="utf-8").splitlines()
out = []
saw_p = False
saw_e = False
saw_s = False
for line in lines:
    if re.match(r"^\s*Prolog\s*=", line):
        out.append(f"Prolog={prolog}")
        saw_p = True
    elif re.match(r"^\s*Epilog\s*=", line):
        out.append(f"Epilog={epilog}")
        saw_e = True
    elif re.match(r"^\s*JobSubmitPlugins\s*=", line):
        out.append("JobSubmitPlugins=lua")
        saw_s = True
    else:
        out.append(line)
if not saw_p:
    out.append(f"Prolog={prolog}")
if not saw_e:
    out.append(f"Epilog={epilog}")
if not saw_s:
    out.append("JobSubmitPlugins=lua")
tmp = conf_path.with_suffix(".conf.tmp")
tmp.write_text("\n".join(out) + "\n", encoding="utf-8")
tmp.chmod(0o644)
tmp.replace(conf_path)
PY
            scontrol reconfigure
        fi
    elif [ "$submit_ok" -eq 0 ] && [ "$MODE" = "apply" ]; then
        scontrol reconfigure
    fi
    report "APPLIED" "slurm-hooks" "Prolog/Epilog/job_submit.lua installed and Slurm reconfigured"
}

# ---------------------------------------------------------------------------
# Component 2: separate-UID rfc9162-signer (SLSA L3)
# ---------------------------------------------------------------------------
handle_rfc9162_signer() {
    local src_signerd="$TARGET_HOME/.local/bin/rg-rfc9162-signerd"
    local src_sidecar="$TARGET_HOME/.local/bin/rfc9162-sidecar"
    local src_key="$TARGET_HOME/.config/rfc9162/host.pem"
    local src_pub="$TARGET_HOME/.config/rfc9162/host.pub"

    local allow_roots=(
        "$TARGET_HOME/logs/runs"
        "$TARGET_HOME/.local/state/rg-job-log"
        "$TARGET_HOME/.local/state/rg-reframe-cicb"
        "$TARGET_HOME/.local/state/rg-kache"
        "$TARGET_HOME/.cache/kache"
        "$TARGET_HOME/.cache/reframe-cicb"
    )

    local has_tpm2=0
    if command -v systemd-creds >/dev/null 2>&1 && systemd-analyze has-tpm2 >/dev/null 2>&1; then
        has_tpm2=1
    fi

    local active=0 acl_ok=0 tpm_ok=1
    if systemctl is-active --quiet rg-rfc9162-signer.service 2>/dev/null \
       && [ -S /run/rg-rfc9162-signer/signer.sock ] \
       && id "$SIGNER_USER" >/dev/null 2>&1; then
        active=1
        if [ "$(id -u)" -eq 0 ] && command -v runuser >/dev/null 2>&1; then
            if runuser -u "$SIGNER_USER" -- test -w "$TARGET_HOME/.local/state/rg-job-log" 2>/dev/null \
               && runuser -u "$SIGNER_USER" -- test -w "$TARGET_HOME/logs/runs" 2>/dev/null; then
                acl_ok=1
            fi
        elif command -v getfacl >/dev/null 2>&1; then
            if getfacl -p "$TARGET_HOME" 2>/dev/null | grep -Eq "^user:${SIGNER_USER}:--x$"; then
                acl_ok=1
            fi
        else
            acl_ok=1
        fi
        if [ "$acl_ok" -eq 1 ] && command -v getfacl >/dev/null 2>&1; then
            if [ -d "$TARGET_HOME/.local/state/rg-kache" ] \
               && ! getfacl -p "$TARGET_HOME/.local/state/rg-kache" 2>/dev/null | grep -Eq "^default:user:${TARGET_USER}:rwx$"; then
                acl_ok=0
            fi
            if [ "$acl_ok" -eq 1 ] && [ -d /run/rg-rfc9162-signer ] \
               && ! getfacl -p /run/rg-rfc9162-signer 2>/dev/null | grep -Eq "^user:${TARGET_USER}:r-x$"; then
                acl_ok=0
            fi
            if [ "$acl_ok" -eq 1 ] && [ -d "$TARGET_HOME/.local/state/rg-kache/admissions/admissions" ]; then
                local sample_signer_file=""
                sample_signer_file="$(find "$TARGET_HOME/.local/state/rg-kache/admissions/admissions" -maxdepth 1 -user "$SIGNER_USER" -type f -print -quit 2>/dev/null || true)"
                if [ -n "$sample_signer_file" ] \
                   && ! getfacl -p "$sample_signer_file" 2>/dev/null | grep -Eq "^user:${TARGET_USER}:rw"; then
                    acl_ok=0
                fi
            fi
        fi
        if [ "$acl_ok" -eq 1 ] && [ -x "$src_signerd" ] && [ -x /usr/local/bin/rg-rfc9162-signerd ]; then
            cmp -s "$src_signerd" /usr/local/bin/rg-rfc9162-signerd || acl_ok=0
        fi
        if [ "$has_tpm2" -eq 1 ]; then
            if [ ! -f "$SIGNER_CRED" ] \
               || [ -e "$SIGNER_KEY" ] \
               || ! grep -Fq "LoadCredentialEncrypted=signing-key:${SIGNER_CRED}" "$SIGNER_UNIT" 2>/dev/null; then
                tpm_ok=0
            fi
        fi
    fi

    if [ "$active" -eq 1 ] && [ "$acl_ok" -eq 1 ] && [ "$tpm_ok" -eq 1 ]; then
        if [ "$has_tpm2" -eq 1 ]; then
            report "PASS" "rfc9162-signer" "separate-UID rg-rfc9162-signer.service active at /run/rg-rfc9162-signer/signer.sock (TPM2 PCR 7 sealed)"
        else
            report "PASS" "rfc9162-signer" "separate-UID rg-rfc9162-signer.service active at /run/rg-rfc9162-signer/signer.sock"
        fi
        if [ -f "$src_key" ]; then
            report "WARN" "rfc9162-user-key" "plaintext $src_key still present in $TARGET_USER home; back up to pass and retire it so UID $TARGET_UID cannot read the key"
        fi
        return 0
    fi

    if [ "$MODE" = "check" ]; then
        if [ "$active" -eq 1 ] && [ "$acl_ok" -eq 1 ] && [ "$tpm_ok" -eq 0 ]; then
            report "NEEDS-ROOT-APPLY" "rfc9162-signer" "seal signer key to TPM2 PCR 7 (systemd-creds), switch rg-rfc9162-signer.service to LoadCredentialEncrypted, and retire plaintext $SIGNER_KEY"
        elif [ "$active" -eq 1 ]; then
            report "NEEDS-ROOT-APPLY" "rfc9162-signer" "sync signerd binary, grant dual-UID ledger ACLs and socket ACL for $TARGET_USER on /run/rg-rfc9162-signer"
        else
            report "NEEDS-ROOT-APPLY" "rfc9162-signer" "provision system user $SIGNER_USER, mode-0400 $SIGNER_KEY (TPM2-sealed when available), and enable rg-rfc9162-signer.service"
        fi
        return 0
    fi

    [ -x "$src_signerd" ] || die "missing $src_signerd"
    [ -x "$src_sidecar" ] || die "missing $src_sidecar"

    report "PLAN" "rfc9162-signer" "provision separate-UID SLSA L3 signer daemon (tpm2=$has_tpm2) and ledger ACLs for user $TARGET_USER (uid=$TARGET_UID)"
    if [ "$MODE" = "dry-run" ]; then
        printf '  DRY-RUN: groupadd/useradd --system %s; usermod -aG %s %s\n' "$SIGNER_USER" "$SIGNER_GROUP" "$TARGET_USER"
        printf '  DRY-RUN: install /usr/local/bin/{rg-rfc9162-signerd,rfc9162-sidecar}\n'
        if [ "$has_tpm2" -eq 1 ]; then
            printf '  DRY-RUN: systemd-creds encrypt --name=signing-key --with-key=host+tpm2 --tpm2-pcrs=7 -> %s (0400 root:root)\n' "$SIGNER_CRED"
            printf '  DRY-RUN: verify decrypt round-trip + daemon health/pubkey, then retire plaintext %s\n' "$SIGNER_KEY"
        else
            printf '  DRY-RUN: install -m 0400 -o %s -g %s %s %s\n' "$SIGNER_USER" "$SIGNER_GROUP" "$src_key" "$SIGNER_KEY"
        fi
        printf '  DRY-RUN: setfacl u:%s:--x on %s parents and rwX+default on allowed roots\n' "$SIGNER_USER" "$TARGET_HOME"
        printf '  DRY-RUN: write %s && systemctl daemon-reload && systemctl enable --now rg-rfc9162-signer.service\n' "$SIGNER_UNIT"
        return 0
    fi

    getent group "$SIGNER_GROUP" >/dev/null 2>&1 || groupadd --system "$SIGNER_GROUP"
    id "$SIGNER_USER" >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin -g "$SIGNER_GROUP" "$SIGNER_USER"
    id -nG "$TARGET_USER" | tr ' ' '\n' | grep -Fxq "$SIGNER_GROUP" || usermod -aG "$SIGNER_GROUP" "$TARGET_USER"

    install -m 0755 -o root -g root "$src_signerd" /usr/local/bin/rg-rfc9162-signerd
    install -m 0755 -o root -g root "$src_sidecar" /usr/local/bin/rfc9162-sidecar

    install -d -m 0750 -o "$SIGNER_USER" -g "$SIGNER_GROUP" "$SIGNER_KEY_DIR"
    if [ -r "$src_pub" ]; then
        install -m 0644 -o root -g root "$src_pub" "$SIGNER_PUB"
    fi

    local signer_origin="auto"
    if [ -r "$SIGNER_PUB" ]; then
        local pub_origin=""
        pub_origin="$(head -n 1 "$SIGNER_PUB" | cut -d+ -f1 | tr -d '\r\n')"
        [ -n "$pub_origin" ] && signer_origin="$pub_origin"
    fi

    local cred_line="" key_arg="$SIGNER_KEY"
    if [ "$has_tpm2" -eq 1 ]; then
        if [ ! -f "$SIGNER_CRED" ]; then
            local seal_src=""
            if [ -r "$SIGNER_KEY" ]; then
                seal_src="$SIGNER_KEY"
            elif [ -r "$src_key" ]; then
                seal_src="$src_key"
            else
                die "signing key absent at $SIGNER_CRED, $SIGNER_KEY, and $src_key (generate via rg-job-log keygen first)"
            fi
            local tmp_cred="${SIGNER_CRED}.tmp.$$"
            systemd-creds setup >/dev/null 2>&1 || true
            systemd-creds encrypt --name=signing-key --with-key=host+tpm2 --tpm2-pcrs=7 "$seal_src" "$tmp_cred"
            if ! systemd-creds decrypt --name=signing-key "$tmp_cred" - | cmp -s - "$seal_src"; then
                unlink "$tmp_cred" 2>/dev/null || true
                die "TPM2 credential round-trip verification failed for $SIGNER_CRED"
            fi
            install -m 0400 -o root -g root "$tmp_cred" "$SIGNER_CRED"
            unlink "$tmp_cred"
        else
            chown root:root "$SIGNER_CRED"
            chmod 0400 "$SIGNER_CRED"
        fi
        cred_line="LoadCredentialEncrypted=signing-key:${SIGNER_CRED}"
        key_arg="%d/signing-key"
    else
        if [ ! -e "$SIGNER_KEY" ] && [ -r "$src_key" ]; then
            install -m 0400 -o "$SIGNER_USER" -g "$SIGNER_GROUP" "$src_key" "$SIGNER_KEY"
        elif [ -e "$SIGNER_KEY" ]; then
            chown "$SIGNER_USER:$SIGNER_GROUP" "$SIGNER_KEY"
            chmod 0400 "$SIGNER_KEY"
        else
            die "signing key absent at both $SIGNER_KEY and $src_key (generate via rg-job-log keygen first)"
        fi
    fi

    if command -v setfacl >/dev/null 2>&1; then
        for parent_dir in \
            "$TARGET_HOME" \
            "$TARGET_HOME/logs" \
            "$TARGET_HOME/.local" \
            "$TARGET_HOME/.local/state" \
            "$TARGET_HOME/.cache"; do
            [ -d "$parent_dir" ] && setfacl -m "u:${SIGNER_USER}:--x" "$parent_dir"
        done
    fi

    local root_flags=""
    for r in "${allow_roots[@]}"; do
        install -d -m 0775 -o "$TARGET_USER" -g "$SIGNER_GROUP" "$r"
        if command -v setfacl >/dev/null 2>&1; then
            if [ "$r" = "$TARGET_HOME/.cache/kache" ]; then
                # Avoid walking tens of thousands of immutable CAS blobs; keep top-level + default ACLs.
                setfacl -m "u:${TARGET_USER}:rwX,u:${SIGNER_USER}:rwX" "$r"
                setfacl -m "d:u:${TARGET_USER}:rwX,d:u:${SIGNER_USER}:rwX" "$r"
            else
                setfacl -R -m "u:${TARGET_USER}:rwX,u:${SIGNER_USER}:rwX" "$r"
                find "$r" -type d -exec setfacl -m "d:u:${TARGET_USER}:rwX,d:u:${SIGNER_USER}:rwX" {} +
            fi
        fi
        root_flags+=" --allow-root $r"
    done

    cat >"$SIGNER_UNIT" <<EOF
[Unit]
Description=Isolated RFC 9162 / C2SP Checkpoint & SCITT Provenance Signer Daemon (SLSA L3)
After=local-fs.target

[Service]
Type=simple
User=${SIGNER_USER}
Group=${SIGNER_GROUP}
RuntimeDirectory=rg-rfc9162-signer
RuntimeDirectoryMode=0750
${cred_line}
ExecStart=/usr/local/bin/rg-rfc9162-signerd serve \\
  --socket /run/rg-rfc9162-signer/signer.sock \\
  --socket-mode 0660 \\
  --key ${key_arg} \\
  --origin ${signer_origin} \\
  --allow-uid ${TARGET_UID} \\
  --allow-uid 0 \\
  ${root_flags}
ExecStartPost=+/usr/bin/sh -c '[ -x /usr/bin/setfacl ] || exit 0; /usr/bin/setfacl -m u:${TARGET_USER}:rx /run/rg-rfc9162-signer; i=0; while [ "\$i" -lt 30 ]; do if [ -S /run/rg-rfc9162-signer/signer.sock ]; then exec /usr/bin/setfacl -m u:${TARGET_USER}:rw /run/rg-rfc9162-signer/signer.sock; fi; i=\$((i+1)); sleep 0.1; done'
Restart=on-failure
RestartSec=2s
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=${allow_roots[*]} /run/rg-rfc9162-signer
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_UNIX
SystemCallFilter=@system-service
UMask=0027

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "$SIGNER_UNIT"
    systemctl daemon-reload
    systemctl enable rg-rfc9162-signer.service
    systemctl restart rg-rfc9162-signer.service
    local tries=0 health_out=""
    while [ "$tries" -lt 40 ]; do
        if [ -S /run/rg-rfc9162-signer/signer.sock ] \
           && health_out="$(/usr/local/bin/rg-rfc9162-signerd request --socket /run/rg-rfc9162-signer/signer.sock --op health 2>/dev/null)"; then
            break
        fi
        tries=$((tries + 1))
        sleep 0.1
    done
    [ -n "$health_out" ] || die "rg-rfc9162-signer.service health check failed after restart"
    if [ -r "$SIGNER_PUB" ]; then
        local expected_pub=""
        expected_pub="$(head -n 1 "$SIGNER_PUB" | tr -d '\r\n')"
        if [ -n "$expected_pub" ] && ! grep -Fq "$expected_pub" <<<"$health_out"; then
            die "signer health verifier did not match $SIGNER_PUB; keeping existing key material intact"
        fi
    fi
    if [ "$has_tpm2" -eq 1 ] && [ -f "$SIGNER_CRED" ] && [ -e "$SIGNER_KEY" ]; then
        unlink "$SIGNER_KEY"
    fi
    if [ "$has_tpm2" -eq 1 ]; then
        report "APPLIED" "rfc9162-signer" "active at /run/rg-rfc9162-signer/signer.sock with TPM2 PCR 7 sealed key (plaintext $SIGNER_KEY retired)"
    else
        report "APPLIED" "rfc9162-signer" "active at /run/rg-rfc9162-signer/signer.sock with dual-UID ledger and socket ACLs for $TARGET_USER"
    fi
    if [ -f "$src_key" ]; then
        report "WARN" "rfc9162-user-key" "plaintext $src_key still present in $TARGET_USER home; back up to pass and retire it so UID $TARGET_UID cannot read the key"
    fi
}

# ---------------------------------------------------------------------------
# Component 3: system Btrfs subvolumes (Layer 4)
# ---------------------------------------------------------------------------
handle_btrfs_subvols() {
    if [ "$(findmnt -no FSTYPE --target / 2>/dev/null || true)" != "btrfs" ]; then
        report "SKIP" "btrfs-subvols" "root filesystem is not Btrfs"
        return 0
    fi
    local rg_storage=""
    if [ -x "$TARGET_HOME/.local/bin/rg-storage" ]; then
        rg_storage="$TARGET_HOME/.local/bin/rg-storage"
    else
        rg_storage="$(command -v rg-storage || true)"
    fi
    if [ -z "$rg_storage" ] || [ ! -x "$rg_storage" ]; then
        report "WARN" "btrfs-subvols" "rg-storage binary not found"
        return 0
    fi

    local rtrash_bin=""
    if [ -x "$TARGET_HOME/.local/bin/rtrash" ]; then
        rtrash_bin="$TARGET_HOME/.local/bin/rtrash"
    else
        rtrash_bin="$(command -v rtrash || true)"
    fi
    local rtrash_args=()
    if [ -n "$rtrash_bin" ] && [ -x "$rtrash_bin" ]; then
        rtrash_args=(--rtrash "$rtrash_bin")
    fi

    local sbin_sync_needed=0
    if [ -x /usr/local/sbin/rg-storage ] && [ -x "$TARGET_HOME/.local/bin/rg-storage" ] \
       && ! cmp -s "$TARGET_HOME/.local/bin/rg-storage" /usr/local/sbin/rg-storage; then
        sbin_sync_needed=1
    fi
    if [ -x /usr/local/sbin/rtrash ] && [ -x "$TARGET_HOME/.local/bin/rtrash" ] \
       && ! cmp -s "$TARGET_HOME/.local/bin/rtrash" /usr/local/sbin/rtrash; then
        sbin_sync_needed=1
    fi

    if [ "$sbin_sync_needed" -eq 0 ] \
       && "$rg_storage" subvol audit \
        --reflink-path /var/cache/ccache \
        --nodatacow-path /var/lib/systemd/coredump \
        --nodatacow-path /tmp >/dev/null 2>&1; then
        report "PASS" "btrfs-subvols" "/var/cache/ccache (CoW), /var/lib/systemd/coredump (+C), /tmp (+C) audited clean"
        return 0
    fi

    if [ "$MODE" = "check" ]; then
        report "NEEDS-ROOT-APPLY" "btrfs-subvols" "migrate /var/lib/systemd/coredump (+C 2GiB), /tmp (+C 32GiB), /var/cache/ccache (CoW 56GiB) and sync /usr/local/sbin/{rg-storage,rtrash}"
        return 0
    fi

    report "PLAN" "btrfs-subvols" "configure system Btrfs squotas and CoW/NoCOW subvolumes via $rg_storage"
    if [ -x /usr/local/sbin/rg-storage ] && [ -x "$TARGET_HOME/.local/bin/rg-storage" ] \
       && ! cmp -s "$TARGET_HOME/.local/bin/rg-storage" /usr/local/sbin/rg-storage; then
        run_cmd install -m 0755 -o root -g root "$TARGET_HOME/.local/bin/rg-storage" /usr/local/sbin/rg-storage
    fi
    if [ -x /usr/local/sbin/rtrash ] && [ -x "$TARGET_HOME/.local/bin/rtrash" ] \
       && ! cmp -s "$TARGET_HOME/.local/bin/rtrash" /usr/local/sbin/rtrash; then
        run_cmd install -m 0755 -o root -g root "$TARGET_HOME/.local/bin/rtrash" /usr/local/sbin/rtrash
    fi
    run_cmd "$rg_storage" btrfs quota enable --simple /
    run_cmd "$rg_storage" subvol migrate --copy-mode=alloc --nodatacow --limit 2GiB "${rtrash_args[@]}" /var/lib/systemd/coredump
    run_cmd "$rg_storage" subvol migrate --copy-mode=alloc --nodatacow --limit 32GiB "${rtrash_args[@]}" /tmp
    if [ -d /var/cache/ccache ]; then
        run_cmd "$rg_storage" subvol migrate --copy-mode=alloc --require-cow --limit 56GiB "${rtrash_args[@]}" /var/cache/ccache
    else
        run_cmd "$rg_storage" subvol ensure --require-cow --limit 56GiB /var/cache/ccache
    fi
    if [ "$MODE" = "apply" ]; then
        "$rg_storage" subvol audit \
            --reflink-path /var/cache/ccache \
            --nodatacow-path /var/lib/systemd/coredump \
            --nodatacow-path /tmp
    fi
    report "APPLIED" "btrfs-subvols" "system Btrfs subvolumes migrated and audited"
}

# ---------------------------------------------------------------------------
# Component 4: Nix caps reconciliation (single-writer nix.conf + mask nix-gc)
# ---------------------------------------------------------------------------
handle_nix_hook() {
    [ -f /etc/nix/nix.conf ] || { report "SKIP" "nix-hook" "/etc/nix/nix.conf absent"; return 0; }
    local host_toml_src="$TARGET_HOME/.local/share/rgam5terra/rg-storage-host.toml"
    local host_toml_dst="/etc/rg-storage/host.toml"
    local rg_storage=""
    for cand in "$TARGET_HOME/.local/bin/rg-storage" /usr/local/sbin/rg-storage /usr/local/bin/rg-storage; do
        if [ -x "$cand" ]; then
            rg_storage="$cand"
            break
        fi
    done

    if [ ! -f "$host_toml_src" ]; then
        report "SKIP" "nix-hook" "$host_toml_src absent on this host"
        return 0
    fi
    if [ -z "$rg_storage" ]; then
        report "NEEDS-ROOT-APPLY" "nix-hook" "rg-storage binary not found; cannot reconcile /etc/rg-storage/host.toml"
        return 0
    fi

    local toml_ok=0 caps_ok=0 gc_masked=0 sbin_ok=1 nix_mem_ok=1
    if [ -f "$host_toml_dst" ] && cmp -s "$host_toml_src" "$host_toml_dst"; then
        toml_ok=1
    fi
    if [ -x /usr/local/sbin/rg-storage ] && [ -x "$TARGET_HOME/.local/bin/rg-storage" ] \
       && ! cmp -s "$TARGET_HOME/.local/bin/rg-storage" /usr/local/sbin/rg-storage; then
        sbin_ok=0
    fi
    if [ -f "$NIX_MEM_SRC" ] && { [ ! -f "$NIX_MEM_DST" ] || ! cmp -s "$NIX_MEM_SRC" "$NIX_MEM_DST"; }; then
        nix_mem_ok=0
    fi
    if [ "$toml_ok" -eq 1 ] && "$rg_storage" caps check --config "$host_toml_dst" >/dev/null 2>&1; then
        caps_ok=1
    fi
    case "$(systemctl is-enabled nix-gc.timer 2>/dev/null || true)" in
        enabled|enabled-runtime) gc_masked=0 ;;
        *) gc_masked=1 ;;
    esac

    if [ "$toml_ok" -eq 1 ] && [ "$caps_ok" -eq 1 ] && [ "$gc_masked" -eq 1 ] && [ "$sbin_ok" -eq 1 ] && [ "$nix_mem_ok" -eq 1 ]; then
        report "PASS" "nix-hook" "/etc/rg-storage/host.toml and nix-daemon limits in sync, nix.conf managed single-writer, bare nix-gc.timer masked"
        return 0
    fi

    if [ "$MODE" = "check" ]; then
        report "NEEDS-ROOT-APPLY" "nix-hook" "sync /etc/rg-storage/host.toml, $NIX_MEM_DST, /usr/local/sbin/rg-storage and run rg-storage caps apply"
        return 0
    fi

    report "PLAN" "nix-hook" "sync /usr/local/sbin/rg-storage, /etc/rg-storage/host.toml, and $NIX_MEM_DST, then apply rg-storage caps"
    if [ "$sbin_ok" -eq 0 ] && [ -x "$TARGET_HOME/.local/bin/rg-storage" ]; then
        run_cmd install -m 0755 -o root -g root "$TARGET_HOME/.local/bin/rg-storage" /usr/local/sbin/rg-storage
        rg_storage="/usr/local/sbin/rg-storage"
    fi
    run_cmd install -D -m 0644 -o root -g root "$host_toml_src" "$host_toml_dst"
    if [ "$nix_mem_ok" -eq 0 ] && [ -f "$NIX_MEM_SRC" ]; then
        run_cmd install -D -m 0644 -o root -g root "$NIX_MEM_SRC" "$NIX_MEM_DST"
        run_cmd systemctl daemon-reload
    fi
    run_cmd "$rg_storage" caps apply --config "$host_toml_dst"
    if [ "$MODE" = "apply" ]; then
        "$rg_storage" caps check --config "$host_toml_dst"
        report "APPLIED" "nix-hook" "reconciled /etc/rg-storage/host.toml, /etc/nix/nix.conf, $NIX_MEM_DST, and masked bare nix-gc.timer"
    fi
}

# ---------------------------------------------------------------------------
# Component 5: Narrow Slurm node gate for heavy non-Slurm work
# ---------------------------------------------------------------------------
handle_slurm_node_gate() {
    [ -f "$SLURM_CONF" ] || { report "SKIP" "slurm-node-gate" "$SLURM_CONF absent on this host"; return 0; }
    local gate_bin="/usr/local/sbin/rg-terra-node-gate"
    local sudoers_file="/etc/sudoers.d/90-rg-terra-node-gate"

    if [ -x "$gate_bin" ] && {
        [ -f "$sudoers_file" ] \
            || { [ "$(id -u)" -ne 0 ] && [ ! -r /etc/sudoers.d ] && sudo -n -l "$gate_bin" >/dev/null 2>&1; }
    }; then
        report "PASS" "slurm-node-gate" "$gate_bin and $sudoers_file installed"
        return 0
    fi

    if [ "$MODE" = "check" ]; then
        report "NEEDS-ROOT-APPLY" "slurm-node-gate" "install $gate_bin and narrow NOPASSWD sudoers rule for $TARGET_USER (heavy work outside Slurm drain/resume only)"
        return 0
    fi

    report "PLAN" "slurm-node-gate" "install $gate_bin and $sudoers_file validated with visudo"
    if [ "$MODE" = "dry-run" ]; then
        printf '  DRY-RUN: install 0755 root:root %s\n' "$gate_bin"
        printf '  DRY-RUN: install 0440 root:root %s (visudo -cf verified)\n' "$sudoers_file"
        return 0
    fi

    cat >"$gate_bin" <<'EOF'
#!/usr/bin/env bash
# Narrow root helper for rg-terra-slurm-reaper.
# Permits ONLY draining/resuming a Slurm node when the reason starts with
# "heavy work outside Slurm:". Never alters unrelated admin drain states.
set -euo pipefail
export SLURM_CONF=${SLURM_CONF:-/etc/slurm-llnl/slurm.conf}
PREFIX="heavy work outside Slurm:"

action="${1:-}"
node="${2:-}"
reason="${3:-}"
[[ "$node" =~ ^[A-Za-z0-9._-]+$ ]] || { printf 'invalid node name\n' >&2; exit 2; }

cur_line="$(scontrol -o show node "$node" 2>/dev/null | head -1 || true)"
cur_reason="$(sed -n 's/.* Reason=\(.*\)/\1/p' <<<"$cur_line" | sed 's/ [A-Z][A-Za-z0-9_]*=.*//' || true)"
cur_state="$(grep -oE '(^| )State=[^ ]+' <<<"$cur_line" | head -1 | cut -d= -f2 || true)"

case "$action" in
    drain)
        [[ "$reason" == "$PREFIX"* ]] || { printf 'refusing drain without required prefix\n' >&2; exit 2; }
        if [[ "$cur_state" == *DRAIN* ]] && [[ -n "$cur_reason" ]] && [[ "$cur_reason" != "$PREFIX"* ]]; then
            printf 'refusing to overwrite unrelated admin drain reason: %s\n' "$cur_reason" >&2
            exit 3
        fi
        exec scontrol update "NodeName=$node" State=DRAIN "Reason=$reason"
        ;;
    resume)
        if [[ "$cur_state" != *DRAIN* ]]; then
            exit 0
        fi
        if [[ "$cur_reason" != "$PREFIX"* ]]; then
            printf 'refusing to resume node with unrelated drain reason: %s\n' "$cur_reason" >&2
            exit 3
        fi
        exec scontrol update "NodeName=$node" State=RESUME
        ;;
    *)
        printf 'usage: %s drain <node> "heavy work outside Slurm: ..." | resume <node>\n' "$0" >&2
        exit 2
        ;;
esac
EOF
    chown root:root "$gate_bin"
    chmod 0755 "$gate_bin"

    local sudo_rule
    sudo_rule="$(printf '%s ALL=(root) NOPASSWD: %s\n' "$TARGET_USER" "$gate_bin")"
    printf '%s\n' "$sudo_rule" | visudo -cf -
    install -d -m 0750 -o root -g root /etc/sudoers.d
    printf '%s\n' "$sudo_rule" >"$sudoers_file"
    chown root:root "$sudoers_file"
    chmod 0440 "$sudoers_file"
    visudo -cf "$sudoers_file"
    report "APPLIED" "slurm-node-gate" "installed $gate_bin and validated $sudoers_file"
}

# ---------------------------------------------------------------------------
# Component 6: Persist slurmstepd.scope MemoryHigh brake across reboots
# ---------------------------------------------------------------------------
handle_slurm_brake() {
    [ -f "$SLURM_CONF" ] || { report "SKIP" "slurm-brake" "$SLURM_CONF absent on this host"; return 0; }
    if ! grep -Eq '^NodeName=.*RealMemory=53248( |$)' "$SLURM_CONF"; then
        report "SKIP" "slurm-brake" "RealMemory=53248 overcommit not configured in $SLURM_CONF"
        return 0
    fi

    local brake_dropin="/etc/systemd/system/slurmstepd.scope.d/50-share-processors.conf"
    local desired="[Scope]
MemoryHigh=36864M
"
    if [ -f "$brake_dropin" ] && [ "$(cat "$brake_dropin")" = "${desired%$'\n'}" ]; then
        report "PASS" "slurm-brake" "$brake_dropin persisted (MemoryHigh=36864M)"
        return 0
    fi

    if [ "$MODE" = "check" ]; then
        report "NEEDS-ROOT-APPLY" "slurm-brake" "persist $brake_dropin (MemoryHigh=36864M) so 52 GiB Slurm overcommit keeps its memory brake after reboot"
        return 0
    fi

    report "PLAN" "slurm-brake" "install $brake_dropin (MemoryHigh=36864M) and reload systemd"
    if [ "$MODE" = "dry-run" ]; then
        printf '  DRY-RUN: write %s (MemoryHigh=36864M) && systemctl daemon-reload\n' "$brake_dropin"
        return 0
    fi
    install -d -m 0755 -o root -g root /etc/systemd/system/slurmstepd.scope.d
    printf '%s' "$desired" > "$brake_dropin"
    chown root:root "$brake_dropin"
    chmod 0644 "$brake_dropin"
    systemctl daemon-reload
    report "APPLIED" "slurm-brake" "persisted $brake_dropin and reloaded systemd"
}

# ---------------------------------------------------------------------------
# Component 7: Laptop systemd-journald size cap (--laptop-journald)
# ---------------------------------------------------------------------------
handle_laptop_journald() {
    local desired="[Journal]
SystemMaxUse=512M
SystemKeepFree=4G
MaxRetentionSec=14day
"
    if [ -f "$JOURNALD_DROPIN" ] && [ "$(cat "$JOURNALD_DROPIN")" = "${desired%$'\n'}" ]; then
        report "PASS" "laptop-journald" "$JOURNALD_DROPIN present (512M cap)"
        return 0
    fi

    if [ "$MODE" = "check" ]; then
        local usage_str
        usage_str="$(journalctl --disk-usage 2>/dev/null || echo 'unknown')"
        report "NEEDS-ROOT-APPLY" "laptop-journald" "install $JOURNALD_DROPIN (512M cap; current: $usage_str)"
        return 0
    fi

    report "PLAN" "laptop-journald" "write $JOURNALD_DROPIN, reload systemd-journald, vacuum to 512M"
    if [ "$MODE" = "dry-run" ]; then
        printf '  DRY-RUN: write %s && systemctl restart systemd-journald && journalctl --vacuum-size=512M\n' "$JOURNALD_DROPIN"
        return 0
    fi
    install -d -m 0755 /etc/systemd/journald.conf.d
    printf '%s' "$desired" > "$JOURNALD_DROPIN"
    chmod 0644 "$JOURNALD_DROPIN"
    systemctl restart systemd-journald.service
    journalctl --vacuum-size=512M
    report "APPLIED" "laptop-journald" "journald capped at 512M and vacuumed"
}

if [ "$LAPTOP_JOURNALD" -eq 1 ]; then
    handle_laptop_journald
else
    should_run "slurm-hooks" && handle_slurm_hooks
    should_run "rfc9162-signer" && handle_rfc9162_signer
    should_run "btrfs-subvols" && handle_btrfs_subvols
    should_run "nix-hook" && handle_nix_hook
    should_run "slurm-node-gate" && handle_slurm_node_gate
    should_run "slurm-brake" && handle_slurm_brake
fi

if [ "$MODE" = "check" ] && [ "$NEEDS_APPLY" -gt 0 ]; then
    printf '\nSummary: %d component(s) need root --apply (inspect with --dry-run first).\n' "$NEEDS_APPLY"
    exit 10
fi
exit 0
