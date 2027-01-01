# shellcheck shell=bash
# Shared environment normalization for the session launcher and its background
# leader service. Both sides must produce identical fingerprinted environments
# so interactive windows can attach to the shared leader daemon.

rg_grok_dedup_colon_var() {
    local var="$1"
    [ -n "${!var+set}" ] || return 0
    local val="${!var}"
    [ -n "$val" ] || return 0
    local -A seen=()
    local -a parts=() out=()
    local entry
    IFS=: read -r -a parts <<< "$val"
    for entry in "${parts[@]}"; do
        [ -n "$entry" ] || continue
        [ -n "${seen[$entry]:-}" ] && continue
        seen["$entry"]=1
        out+=("$entry")
    done
    local IFS=:
    printf -v "$var" '%s' "${out[*]}"
    # shellcheck disable=SC2163
    export "$var"
}

rg_grok_load_shell_env() {
    local shell_home="$HOME/.config/shellrc"
    local _had_e=0 _had_u=0
    [[ $- == *e* ]] && _had_e=1
    [[ $- == *u* ]] && _had_u=1
    set +eu
    if [ -d "$shell_home/posix.d" ]; then
        export shellHome="$shell_home"
        local _f
        for _f in \
            05_paths.sh \
            03_exports.sh \
            06_prog_conf.sh \
            07_local_env.sh \
            08_willma.sh \
            09_machine_profile.sh
        do
            # shellcheck source=/dev/null
            [ -r "$shell_home/posix.d/$_f" ] && . "$shell_home/posix.d/$_f"
        done
    fi
    [ -d "$HOME/.pixi/bin" ] && export PATH="$HOME/.pixi/bin:$PATH"
    [ -d "$HOME/.npm-global/bin" ] && export PATH="$HOME/.npm-global/bin:$PATH"
    # shellcheck source=/dev/null
    [ -r "$HOME/.bashrc.local" ] && . "$HOME/.bashrc.local"
    export PATH="$HOME/.local/libexec/rg-git-shim:$PATH"
    export PATH="$HOME/.local/libexec/rg-grok-shim:$PATH"
    (( _had_e )) && set -e
    (( _had_u )) && set -u
    return 0
}

rg_grok_apply_multiplexer_baseline() {
    local mux_bin="$HOME/.local/bin/herdr"
    local mux_dir="${XDG_CONFIG_HOME:-$HOME/.config}/herdr"
    local mux_sock="$mux_dir/herdr.sock"
    local mux_agent="$mux_dir/herdr.sock.agent"
    if [ -z "${HERDR_ENV:-}" ] && [ -x "$mux_bin" ]; then
        export HERDR_ENV=1
        export HERDR_BIN_PATH="$mux_bin"
        export HERDR_SOCKET_PATH="$mux_sock"
        export TERM=xterm-256color
        export COLORTERM=truecolor
        export TERM_PROGRAM=herdr
        local _name _ver
        if read -r _name _ver < <("$mux_bin" --version 2>/dev/null) && [ -n "${_ver:-}" ]; then
            export TERM_PROGRAM_VERSION="$_ver"
        fi
        if [ -S "$mux_agent" ] || [ -L "$mux_agent" ]; then
            export SSH_AUTH_SOCK="$mux_agent"
        fi
    fi
}

rg_grok_normalize_env() {
    # Systemd unit metadata differs between the leader service and terminal
    # host services and is included in the daemon environment fingerprint.
    unset \
        INVOCATION_ID \
        JOURNAL_STREAM \
        SYSTEMD_EXEC_PID \
        MEMORY_PRESSURE_WATCH \
        MEMORY_PRESSURE_WRITE \
        CPU_PRESSURE_WATCH \
        CPU_PRESSURE_WRITE

    # Per-pane, per-command, line-editor, and dynamic theme variables differ
    # across panes or theme switches while the daemon fingerprint hashes them.
    # HERDR_PANE_ID stays set: the daemon ignores it and session hooks read it.
    unset \
        ATUIN_HISTORY_ID \
        HERDR_TAB_ID \
        HERDR_WORKSPACE_ID \
        STARSHIP_SHELL \
        STARSHIP_CONFIG \
        shellHome \
        fish_handle_reflow \
        BAT_THEME \
        DELTA_FEATURES \
        FZF_DEFAULT_OPTS \
        RG_THEME_MODE \
        RG_THEME_PALETTE \
        RG_THEME_WALL \
        RG_LOCKSCREEN_IMAGE \
        RG_SESSIONS_START_MODE

    local _ble_var
    for _ble_var in "${!_ble_@}"; do
        unset "$_ble_var"
    done

    # Keep the shims first and deduplicate colon-separated paths so nested
    # interactive shells match the leader startup environment byte-for-byte.
    if [ -d "$HOME/.local/libexec/rg-git-shim" ]; then
        export PATH="$HOME/.local/libexec/rg-git-shim${PATH:+:$PATH}"
    fi
    if [ -d "$HOME/.local/libexec/rg-grok-shim" ]; then
        export PATH="$HOME/.local/libexec/rg-grok-shim${PATH:+:$PATH}"
    fi
    rg_grok_dedup_colon_var PATH
    rg_grok_dedup_colon_var PERL5LIB
    rg_grok_dedup_colon_var PERL_LOCAL_LIB_ROOT
}

rg_grok_shared_daemon_enabled() {
    local arg cli_choice=""
    for arg in "$@"; do
        case "$arg" in
            --) break ;;
            --no-leader) cli_choice=0 ;;
            --leader) cli_choice=1 ;;
        esac
    done
    if [ -n "$cli_choice" ]; then
        [ "$cli_choice" -eq 1 ]
        return
    fi
    case "${GROK_SHARED_DAEMON:-}" in
        1|true|TRUE|yes|YES) return 0 ;;
        0|false|FALSE|no|NO) return 1 ;;
    esac
    local cfg="${GROK_CONFIG_PATH:-${GROK_HOME:-$HOME/.grok}/config.toml}"
    [ -r "$cfg" ] || return 1
    local section="" line shared=0 use_leader=1
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [ -n "$line" ] || continue
        if [[ $line == \[*\] ]]; then
            section=""
            if [[ $line =~ ^\[[[:blank:]]*(features|cli)[[:blank:]]*\]$ ]]; then
                section=${BASH_REMATCH[1]}
            fi
        elif [[ $line =~ ^(shared_daemon|use_leader)[[:blank:]]*=[[:blank:]]*(true|false)$ ]]; then
            case "$section.${BASH_REMATCH[1]}.${BASH_REMATCH[2]}" in
                features.shared_daemon.true) shared=1 ;;
                features.shared_daemon.false) shared=0 ;;
                cli.use_leader.true) use_leader=1 ;;
                cli.use_leader.false) use_leader=0 ;;
            esac
        fi
    done < "$cfg"
    [ "$shared" -eq 1 ] && [ "$use_leader" -eq 1 ]
}

rg_grok_configure_node_args() {
    local mode="$1"
    shift || true
    [ -z "${GROK_AGENT_HOST_NODE_ARGS+set}" ] || return 0
    # Admission can change a request for the shared service into a
    # separate window. Wait for that decision on the managed desktop.
    if [[ $mode == client && -f "$HOME/.config/systemd/user/agent.slice.d/50-efficiency-cores.conf" ]]; then
        return 0
    fi
    local cache="$HOME/.local/libexec/rg-grok-shim/history-cache.cjs"
    local state=off
    [ ! -e "${XDG_CONFIG_HOME:-$HOME/.config}/rg-sessions/cache-on" ] || state=on
    local cache_on=0
    if [ "${RG_SESSIONS_CACHE:-$state}" = on ] && [ -r "$cache" ]; then
        cache_on=1
    fi
    if [[ $mode == leader || $mode == thin ]] ||
        { [[ $mode == client ]] && rg_grok_shared_daemon_enabled "$@"; }; then
        local node_args="--max-old-space-size=10240 --max-semi-space-size=8"
        if [ "$cache_on" -eq 1 ]; then
            node_args="$node_args --heap-growing-percent=50 --require $cache"
        fi
        export GROK_AGENT_HOST_NODE_ARGS="$node_args"
    elif [ "$cache_on" -eq 1 ]; then
        export GROK_AGENT_HOST_NODE_ARGS="--max-semi-space-size=8 --heap-growing-percent=50 --require $cache"
    fi
}

# A chat that rests for days is packed, and the program does not find a packed one:
# it opens an empty chat instead. Bring back the chat that the arguments name.
rg_grok_unpack_chat() {
    local arg before="" chat="" folder="${GROK_HOME:-$HOME/.grok}/agent-host/sessions"
    for arg in "$@"; do
        case "$before" in
            --resume|-r|--fork) chat=$arg ;;
        esac
        case "$arg" in
            --) break ;;
            --resume=*|--fork=*) chat=${arg#*=} ;;
        esac
        before=$arg
    done
    [[ $chat =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || return 0
    if [ ! -e "$folder/$chat/session.sqlite.zst" ] || [ -e "$folder/$chat/session.sqlite" ]; then
        return 0
    fi
    # Another window can have brought it back in the meantime.
    DIR="$folder" "$HOME/.local/bin/rg-session-pack" unpack "$chat" >&2 || [ -e "$folder/$chat/session.sqlite" ]
}

rg_grok_ensure_leader_service() {
    # A separate window cannot use the default service. Management commands
    # inspect the existing service even when a selector precedes the command.
    if declare -F rg_session_needs_service >/dev/null; then
        rg_session_needs_service || return 0
    fi
    if [[ ${1-} == --unified ]]; then shift; fi
    rg_grok_shared_daemon_enabled "$@" || return 0
    local arg
    for arg in "$@"; do
        case "$arg" in
            --) break ;;
            -h|--help|-v|-V|--version|--leader-socket|--leader-socket=*) return 0 ;;
        esac
    done
    case "${1-}" in
        about|agent-host|ah|cloud|completions|doctor|du|disk-usage|env|help|inspect|leader|login|logout|mcp|models|plugin|sessions|setup|team|trace|update|usage|version|v|whoami|worktree)
            return 0
            ;;
        agent)
            case "${2-}" in
                leader|-h|--help|help) return 0 ;;
            esac
            ;;
    esac
    local unit_file="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/grok-leader.service"
    [ -f "$unit_file" ] || return 0
    command -v systemctl >/dev/null 2>&1 || return 0
    local leader_sock="${GROK_HOME:-$HOME/.grok}/agent-host/daemon.sock.leader.sock"
    local uid="${UID:-}"
    if [ -z "$uid" ]; then
        uid="$(id -u 2>/dev/null || printf '')"
    fi
    local leader_procs="/sys/fs/cgroup/user.slice/user-${uid}.slice/user@${uid}.service/agent.slice/grok-leader.service/cgroup.procs"
    if [ -S "$leader_sock" ] && [ -n "$uid" ] && [ -s "$leader_procs" ]; then
        return 0
    fi
    if ! systemctl --user is-active --quiet grok-leader.service 2>/dev/null; then
        systemctl --user start grok-leader.service >/dev/null 2>&1 || return 0
    fi
    local tries=0
    while [ ! -S "$leader_sock" ] && [ "$tries" -lt 75 ]; do
        systemctl --user is-active --quiet grok-leader.service 2>/dev/null || break
        sleep 0.2
        tries=$((tries + 1))
    done
    return 0
}
