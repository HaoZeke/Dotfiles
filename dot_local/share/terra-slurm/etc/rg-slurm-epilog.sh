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

# Capture kernel-final cgroup v2 peak/OOM/CPU counters before slurmd tears down
# the job cgroup so rg-jobs records sub-3s jobs and final spikes without slurmdbd.
ep_sluid="${SLURM_JOB_SLUID:-}"
ep_name="${SLURM_JOB_NAME:-}"
ep_cpus="${SLURM_JOB_CPUS_PER_NODE:-${SLURM_CPUS_ON_NODE:-}}"
if { [ -z "$ep_sluid" ] || [ -z "$ep_name" ] || [ -z "$ep_cpus" ]; } && command -v squeue >/dev/null 2>&1; then
    IFS=$'\t' read -r sq_sluid sq_cpus sq_name < <(
        squeue -h -j "$job_id" -O 'Sluid:64,NumCPUs:16,Name:256' 2>/dev/null \
            | awk 'NR==1{sl=$1; cp=$2; sub(/^[^ \t]+[ \t]+[^ \t]+[ \t]+/,""); sub(/[ \t]+$/,""); printf "%s\t%s\t%s\n", sl, cp, $0}' \
            || true
    )
    [ -n "$ep_sluid" ] || ep_sluid="${sq_sluid:-}"
    [ -n "$ep_name" ] || ep_name="${sq_name:-}"
    [ -n "$ep_cpus" ] || ep_cpus="${sq_cpus:-}"
fi
epilog_cg=""
for cg_cand in \
    "${ep_sluid:+/sys/fs/cgroup/system.slice/slurmstepd.scope/$ep_sluid}" \
    "/sys/fs/cgroup/system.slice/slurmstepd.scope/job_${job_id}"; do
    if [ -n "$cg_cand" ] && [ -d "$cg_cand" ] && [ -r "$cg_cand/memory.peak" ]; then
        epilog_cg="$cg_cand"
        break
    fi
done
if [ -n "$epilog_cg" ]; then
    ep_peak="$(cat "$epilog_cg/memory.peak" 2>/dev/null || printf '0')"
    ep_max="$(cat "$epilog_cg/memory.max" 2>/dev/null || printf '0')"
    case "$ep_max" in ''|*[!0-9]*) ep_max=0 ;; esac
    case "$ep_peak" in ''|*[!0-9]*) ep_peak=0 ;; esac
    ep_kills="$(awk '$1=="oom_kill"{print $2; exit}' "$epilog_cg/memory.events" 2>/dev/null || printf '0')"
    case "$ep_kills" in ''|*[!0-9]*) ep_kills=0 ;; esac
    ep_cpu="$(awk '$1=="usage_usec"{print $2; exit}' "$epilog_cg/cpu.stat" 2>/dev/null || printf '0')"
    case "$ep_cpu" in ''|*[!0-9]*) ep_cpu=0 ;; esac
    ep_late="$(awk '$1=="some"{for(i=2;i<=NF;i++) if($i~/^total=/){sub(/^total=/,"",$i); print $i; exit}}' "$epilog_cg/cpu.pressure" 2>/dev/null || printf '0')"
    case "$ep_late" in ''|*[!0-9]*) ep_late=0 ;; esac
    ep_name="$(printf '%s' "${ep_name:-}" | tr '\t\r\n' '   ')"
    case "$ep_cpus" in ''|*[!0-9]*) ep_cpus="?" ;; esac
    ep_end="$(date +%s)"
    ep_cg_name="$(basename "$epilog_cg")"
    run_as_user bash -euo pipefail -c '
        dir="${XDG_STATE_HOME:-$HOME/.local/state}/rg-jobs/epilog"
        [ ! -L "$dir" ] || exit 0
        mkdir -p "$dir"
        tmp="$dir/.${1}.tmp.$$"
        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
            "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${10}" >"$tmp"
        chmod 0644 "$tmp"
        mv -f "$tmp" "$dir/${1}.tsv"
    ' -- "$job_id" "$ep_name" "$ep_end" "$ep_cpus" "$ep_max" "$ep_peak" "$ep_kills" "$ep_cpu" "$ep_late" "$ep_cg_name" \
        2>&1 | logger -t rg-slurm-epilog || true
fi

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
