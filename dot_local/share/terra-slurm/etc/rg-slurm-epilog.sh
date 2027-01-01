#!/usr/bin/env bash
# Root-owned Slurm Epilog for Terra (/etc/slurm-llnl/rg-slurm-epilog.sh).
# Tears down any job-scoped Btrfs CoW sandbox via `rg-cow-sandbox epilog` and
# stages any job-registered ephemeral target/debug directory via `rtrash`
# (~/.local/state/rg-slurm-epilog/${SLURM_JOB_ID}.target). Zero bare `rm`.
#
# Always exits 0 so a transient user-directory error can never drain the node.
set -uo pipefail

job_id="${SLURM_JOB_ID:-}"
job_user="${SLURM_JOB_USER:-}"
[ -n "$job_id" ] && [ -n "$job_user" ] || exit 0
case "$job_id" in *[!0-9]*) exit 0 ;; esac
case "$job_user" in root|slurm|""|*[!A-Za-z0-9._-]*) exit 0 ;; esac

user_home="$(getent passwd "$job_user" | cut -d: -f6 || true)"
[ -n "$user_home" ] && [ -d "$user_home" ] || exit 0

run_as_user() {
    if command -v runuser >/dev/null 2>&1; then
        runuser -u "$job_user" -- "$@"
    else
        su -s /bin/bash "$job_user" -c 'exec "$@"' -- "$@"
    fi
}

run_as_user bash -euo pipefail -c '
    export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
    job_id="$1"
    if [ -x "$HOME/.local/bin/rg-cow-sandbox" ] && [ -d "${XDG_STATE_HOME:-$HOME/.local/state}/rg-cow-sandbox/meta" ]; then
        "$HOME/.local/bin/rg-cow-sandbox" epilog --job-id "$job_id" >/dev/null || true
    fi
    req="$HOME/.local/state/rg-slurm-prolog/${job_id}.env"
    if [ -f "$req" ] && [ ! -L "$req" ] && command -v rtrash >/dev/null 2>&1; then
        rtrash put --plain --in-use=ignore -f -- "$req" >/dev/null 2>&1 || true
    fi
    marker="$HOME/.local/state/rg-slurm-epilog/${job_id}.target"
    if [ -f "$marker" ] && [ ! -L "$marker" ] && command -v rtrash >/dev/null 2>&1; then
        while IFS= read -r target_dir; do
            [ -n "$target_dir" ] || continue
            case "$target_dir" in
                "$HOME/"*/target/debug)
                    if [ -d "$target_dir" ] && [ ! -L "$target_dir" ]; then
                        rtrash put --plain --in-use=warn -rf -- "$target_dir" >/dev/null 2>&1 || true
                    fi
                    ;;
            esac
        done <"$marker"
        rtrash put --plain --in-use=ignore -f -- "$marker" >/dev/null 2>&1 || true
    fi
    # SLSA L3 out-of-band sealing of deferred rg-job-log runs via isolated signer socket.
    signer_sock=""
    if [ -S "/run/rg-rfc9162-signer/signer.sock" ] && [ -w "/run/rg-rfc9162-signer/signer.sock" ]; then
        signer_sock="/run/rg-rfc9162-signer/signer.sock"
    elif [ -S "/run/user/$(id -u)/rg-rfc9162-signerd.sock" ]; then
        signer_sock="/run/user/$(id -u)/rg-rfc9162-signerd.sock"
    fi
    if [ -n "$signer_sock" ] && [ -x "$HOME/.local/bin/rg-job-log" ]; then
        for log_root in "$HOME/logs/runs" "${XDG_STATE_HOME:-$HOME/.local/state}/rg-job-log"; do
            [ -d "$log_root" ] || continue
            while IFS= read -r -d "" pending; do
                run_dir="$(dirname "$pending")"
                if grep -Fq "job=${job_id}" "$pending" 2>/dev/null; then
                    "$HOME/.local/bin/rg-job-log" seal --dir "$run_dir" --signer-socket "$signer_sock" >/dev/null 2>&1 || true
                fi
            done < <(find "$log_root" -maxdepth 4 -name ".pending-seal" -print0 2>/dev/null)
        done
    fi
' -- "$job_id" 2>&1 | logger -t rg-slurm-epilog || true

exit 0
