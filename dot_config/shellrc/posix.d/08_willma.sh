# shellcheck shell=bash
# Willma-backed agents get the key from pass at launch, in memory only.
# omp resolves models.yml `apiKey: "!willma-key"` itself; the wrapper adds the
# mnemopi embedding key through a --config overlay read from a pipe, because
# that setting is a literal string and cannot run a command.
#
# When omp targets cursor-sdk (either via explicit --model cursor-sdk/* or via
# default modelRole in ~/.omp/agent/config.yml), always route through
# rg-omp-cursor / rg-cursor so Cursor calls never escape the grund door and
# always run with PI_CURSOR_PI_TOOL_BRIDGE=0 (Cursor-native tools + MCP).
_willma_external_bin() {
    if [ -n "${ZSH_VERSION:-}" ]; then
        whence -p "$1"
    else
        type -P "$1"
    fi
}
_rg_cursor_session_pinned() {
    # A session is pinned only when every proxy variable the child will honor
    # names one canonical door and NO_PROXY cannot skip it. [::1] and localhost
    # are different sockets from the fenced 127.0.0.1:11082 door. Case variants
    # (https_proxy vs HTTPS_PROXY) must not point elsewhere.
    [ "${RG_CURSOR_ACTIVE:-0}" = "1" ] || return 1
    [ -n "${HTTPS_PROXY:-}" ] || return 1
    [ "${HTTPS_PROXY}" = "${HTTP_PROXY:-}" ] || return 1
    [ "${HTTPS_PROXY}" = "${https_proxy:-}" ] || return 1
    [ "${HTTPS_PROXY}" = "${http_proxy:-}" ] || return 1
    [ -n "${ALL_PROXY:-}" ] || return 1
    [ "${ALL_PROXY}" = "${all_proxy:-}" ] || return 1
    case "${NO_PROXY:-}" in
        "localhost,127.0.0.1,::1"|"127.0.0.1,localhost,::1") ;;
        *) return 1 ;;
    esac
    case "${no_proxy:-}" in
        "localhost,127.0.0.1,::1"|"127.0.0.1,localhost,::1") ;;
        *) return 1 ;;
    esac
    case "${HTTPS_PROXY}${ALL_PROXY}" in
        *[@?#\[\]\ \\]*) return 1 ;;
    esac
    if [ "${RG_CURSOR_GRUND_PINNED:-0}" = "1" ]; then
        [ "${HTTPS_PROXY}" = "http://127.0.0.1:11082" ] || return 1
        [ "${ALL_PROXY}" = "socks5h://127.0.0.1:11082" ] || return 1
        return 0
    fi
    [ "${RG_CURSOR_ALLOW_ANY_US:-0}" = "1" ] || return 1
    [[ "${HTTPS_PROXY}" =~ ^http://[A-Za-z0-9.-]+:[1-9][0-9]{0,4}$ ]] || return 1
    [[ "${ALL_PROXY}" =~ ^socks5h://[A-Za-z0-9.-]+:[1-9][0-9]{0,4}$ ]] || return 1
    local http_host socks_host http_port socks_port
    http_host="${HTTPS_PROXY#http://}"
    http_host="${http_host%%:*}"
    socks_host="${ALL_PROXY#socks5h://}"
    socks_host="${socks_host%%:*}"
    http_port="${HTTPS_PROXY##*:}"
    socks_port="${ALL_PROXY##*:}"
    [ "$http_host" = "$socks_host" ] || return 1
    [ "$http_port" = "$socks_port" ] || return 1
    [ "$http_port" -le 65535 ] || return 1
    case "$http_host" in
        localhost|0.0.0.0|::|::1) return 1 ;;
    esac
    return 0
}
_omp_targets_cursor_sdk() {
    if [ "$#" -eq 1 ]; then
        case "$1" in
            --help|-h|--version|-v|-V) return 1 ;;
        esac
    fi
    local model_arg="" provider_arg="" expect_model=0 expect_provider=0 expect_aux=0 arg
    for arg in \
        "${PI_DEFAULT_MODEL:-}" "${PI_ADVISOR_MODEL:-}" "${PI_SMOL_MODEL:-}" \
        "${PI_SLOW_MODEL:-}" "${PI_PLAN_MODEL:-}" "${PI_TASK_MODEL:-}" \
        "${PI_COMMIT_MODEL:-}" "${PI_FALLBACK_MODEL:-}" "${PI_VISION_MODEL:-}"; do
        case "$arg" in
            cursor-sdk/*|cursor/*) return 0 ;;
        esac
    done
    for arg in "$@"; do
        if [ "$expect_model" -eq 1 ]; then
            model_arg="$arg"
            expect_model=0
            continue
        fi
        if [ "$expect_provider" -eq 1 ]; then
            provider_arg="$arg"
            expect_provider=0
            continue
        fi
        if [ "$expect_aux" -eq 1 ]; then
            expect_aux=0
            case "$arg" in
                *cursor-sdk/*|*cursor/*|cursor-sdk|cursor) return 0 ;;
            esac
            continue
        fi
        case "$arg" in
            -m|--model) expect_model=1 ;;
            --model=*) model_arg="${arg#--model=}" ;;
            -m?*) model_arg="${arg#-m}" ;;
            --provider) expect_provider=1 ;;
            --provider=*) provider_arg="${arg#--provider=}" ;;
            --smol|--slow|--plan|--advisor-model|--prewalk-into|--plan-yolo-into|--models) expect_aux=1 ;;
            --smol=*|--slow=*|--plan=*|--advisor-model=*|--prewalk-into=*|--plan-yolo-into=*|--models=*)
                case "${arg#*=}" in
                    *cursor-sdk/*|*cursor/*|cursor-sdk|cursor) return 0 ;;
                esac
                ;;
            cursor-sdk|cursor-sdk/*|cursor|cursor/*) return 0 ;;
        esac
    done
    if [ -n "$provider_arg" ]; then
        case "$provider_arg" in
            cursor-sdk|cursor) return 0 ;;
            *) return 1 ;;
        esac
    fi
    local role="default"
    if [ -n "$model_arg" ]; then
        case "$model_arg" in
            cursor-sdk/*|cursor/*) return 0 ;;
            */*) return 1 ;;
            *) role="$model_arg" ;;
        esac
    fi
    local cfg="$HOME/.omp/agent/config.yml"
    [ -r "$cfg" ] || return 1
    awk -v role="$role" '
        /^modelRoles:[[:space:]]*$/ { in_roles = 1; next }
        in_roles && /^[^[:space:]]/ { in_roles = 0 }
        in_roles && /^[[:space:]]+[A-Za-z0-9_.-]+:[[:space:]]*/ {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            colon = index(line, ":")
            k = substr(line, 1, colon - 1)
            v = substr(line, colon + 1)
            sub(/^[[:space:]]+/, "", v)
            gsub(/^["'\'']|["'\'']$/, "", v)
            if (k == role) {
                role_seen = 1
                if (v ~ /^(cursor-sdk|cursor)\//) role_is_cursor = 1
            }
            if (k == "default" && v ~ /^(cursor-sdk|cursor)\//) {
                default_is_cursor = 1
            }
        }
        END {
            if (role_seen) exit(role_is_cursor ? 0 : 1)
            exit(default_is_cursor ? 0 : 1)
        }
    ' "$cfg"
}
_rg_path_with_bun() {
    local bun_bin="$HOME/.bun/bin"
    if [ ! -d "$bun_bin" ]; then
        printf '%s' "${PATH:-}"
        return 0
    fi
    local out="" inserted=0 entry rest="${PATH:-}:"
    while [ -n "$rest" ]; do
        entry="${rest%%:*}"
        rest="${rest#*:}"
        [ -n "$entry" ] || continue
        [ "$entry" = "$bun_bin" ] && continue
        case "$entry" in
            "$HOME/.local/libexec/rg-"*|"$HOME/.local/bin")
                out="${out:+$out:}$entry"
                ;;
            *)
                if [ "$inserted" -eq 0 ]; then
                    out="${out:+$out:}$bun_bin"
                    inserted=1
                fi
                out="${out:+$out:}$entry"
                ;;
        esac
    done
    [ "$inserted" -eq 1 ] || out="${out:+$out:}$bun_bin"
    printf '%s' "$out"
}
omp() {
    export PI_CURSOR_PI_TOOL_BRIDGE="${PI_CURSOR_PI_TOOL_BRIDGE:-0}"
    if _omp_targets_cursor_sdk "$@"; then
        if ! _rg_cursor_session_pinned; then
            if command -v rg-omp-cursor >/dev/null 2>&1; then
                rg-omp-cursor "$@"
                return $?
            elif [ -x "$HOME/.local/bin/rg-cursor" ] || [ -d "$HOME/.config/rg-us-egress" ]; then
                printf 'omp: refusing to run cursor/cursor-sdk outside rg-omp-cursor / rg-cursor\n' >&2
                return 2
            fi
        fi
    fi
    local k real_omp run_path
    run_path="$(_rg_path_with_bun)"
    if [ -x "$HOME/.bun/bin/omp" ]; then
        real_omp="$HOME/.bun/bin/omp"
    else
        real_omp="omp"
    fi
    if ! _rg_cursor_session_pinned; then
        k=$(willma-key 2>/dev/null) || { PATH="$run_path" env -u CURSOR_API_KEY "$real_omp" "$@"; return; }
        PATH="$run_path" env -u CURSOR_API_KEY "$real_omp" --config <(printf 'mnemopi:\n  embeddingApiKey: "%s"\n' "$k") "$@"
    else
        k=$(willma-key 2>/dev/null) || { PATH="$run_path" command "$real_omp" "$@"; return; }
        PATH="$run_path" command "$real_omp" --config <(printf 'mnemopi:\n  embeddingApiKey: "%s"\n' "$k") "$@"
    fi
}
_opencode_targets_cursor() {
    local expect_model=0 saw_models=0 arg
    for arg in "$@"; do
        if [ "$expect_model" -eq 1 ]; then
            expect_model=0
            case "$arg" in
                cursor/*|cursor-sdk/*) return 0 ;;
            esac
            continue
        fi
        if [ "$saw_models" -eq 1 ]; then
            saw_models=0
            case "$arg" in
                cursor|cursor-sdk) return 0 ;;
            esac
            continue
        fi
        case "$arg" in
            --) break ;;
            models) saw_models=1 ;;
            -m|--model) expect_model=1 ;;
            --model=cursor/*|--model=cursor-sdk/*|-mcursor/*|-mcursor-sdk/*) return 0 ;;
        esac
    done
    return 1
}
_hermes_targets_cursor() {
    local expect_provider=0 expect_model=0 arg
    for arg in "$@"; do
        if [ "$expect_provider" -eq 1 ]; then
            expect_provider=0
            case "$arg" in
                cursor|cursor-sdk|cursor-subscription) return 0 ;;
            esac
            continue
        fi
        if [ "$expect_model" -eq 1 ]; then
            expect_model=0
            case "$arg" in
                cursor/*|cursor-sdk/*) return 0 ;;
            esac
            continue
        fi
        case "$arg" in
            --) break ;;
            --provider) expect_provider=1 ;;
            --provider=cursor|--provider=cursor-sdk|--provider=cursor-subscription) return 0 ;;
            -m|--model) expect_model=1 ;;
            --model=cursor/*|--model=cursor-sdk/*|-mcursor/*|-mcursor-sdk/*) return 0 ;;
        esac
    done
    return 1
}
opencode() {
    if _opencode_targets_cursor "$@"; then
        if ! _rg_cursor_session_pinned; then
            if command -v rg-opencode-cursor >/dev/null 2>&1; then
                rg-opencode-cursor "$@"
                return $?
            elif [ -x "$HOME/.local/bin/rg-cursor" ] || [ -d "$HOME/.config/rg-us-egress" ]; then
                printf 'opencode: refusing to run cursor/* outside rg-opencode-cursor / rg-cursor\n' >&2
                return 2
            fi
        fi
    fi
    local bin
    bin=$(_willma_external_bin opencode) || { printf 'opencode: not found on PATH\n' >&2; return 127; }
    if ! _rg_cursor_session_pinned; then
        env -u CURSOR_API_KEY willma-run "$bin" "$@"
    else
        willma-run "$bin" "$@"
    fi
}
hermes() {
    if _hermes_targets_cursor "$@"; then
        if ! _rg_cursor_session_pinned; then
            if command -v rg-hermes-cursor >/dev/null 2>&1; then
                rg-hermes-cursor "$@"
                return $?
            elif [ -x "$HOME/.local/bin/rg-cursor" ] || [ -d "$HOME/.config/rg-us-egress" ]; then
                printf 'hermes: refusing to run cursor provider outside rg-hermes-cursor / rg-cursor\n' >&2
                return 2
            fi
        fi
    fi
    local bin
    bin=$(_willma_external_bin hermes) || { printf 'hermes: not found on PATH\n' >&2; return 127; }
    if ! _rg_cursor_session_pinned; then
        env -u CURSOR_API_KEY willma-run "$bin" "$@"
    else
        willma-run "$bin" "$@"
    fi
}
