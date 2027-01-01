#!/usr/bin/env bash
# Root-owned Slurm Prolog for Terra (/etc/slurm-llnl/rg-slurm-prolog.sh).
# Prepares a job-scoped Btrfs CoW build sandbox via `rg-cow-sandbox prolog`
# only when the job user has pre-registered a sandbox request file at
# ~/.local/state/rg-slurm-prolog/${SLURM_JOB_ID}.env.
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

req_file="$user_home/.local/state/rg-slurm-prolog/${job_id}.env"
[ -f "$req_file" ] && [ ! -L "$req_file" ] || exit 0

helper="$user_home/.local/bin/rg-cow-sandbox"
[ -x "$helper" ] || exit 0

run_as_user() {
    if command -v runuser >/dev/null 2>&1; then
        runuser -u "$job_user" -- "$@"
    else
        su -s /bin/bash "$job_user" -c 'exec "$@"' -- "$@"
    fi
}

run_as_user bash -euo pipefail -c '
    req="$1"
    job_id="$2"
    helper="$3"
    SANDBOX_NAME=""
    CANONICAL_PATH=""
    BACKEND="auto"
    while IFS="=" read -r key val; do
        case "$key" in
            SANDBOX_NAME) SANDBOX_NAME="$val" ;;
            CANONICAL_PATH) CANONICAL_PATH="$val" ;;
            BACKEND) BACKEND="$val" ;;
        esac
    done <"$req"
    [ -n "$SANDBOX_NAME" ] || exit 0
    args=(prolog --job-id "$job_id" --name "$SANDBOX_NAME" --backend "$BACKEND")
    if [ -n "$CANONICAL_PATH" ]; then
        args+=(--canonical "$CANONICAL_PATH")
    fi
    "$helper" "${args[@]}" >/dev/null
' -- "$req_file" "$job_id" "$helper" 2>&1 | logger -t rg-slurm-prolog || true

exit 0
