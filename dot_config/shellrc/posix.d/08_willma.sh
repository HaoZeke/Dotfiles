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
    [ "${RG_CURSOR_ACTIVE:-0}" = "1" ] || return 1
    [ -n "${HTTPS_PROXY:-}" ] && [ -n "${ALL_PROXY:-}" ] || return 1
    if [ "${RG_CURSOR_ALLOW_ANY_US:-0}" = "1" ]; then
        return 0
    fi
    [ "${RG_CURSOR_GRUND_PINNED:-0}" = "1" ] || return 1
    case "${HTTPS_PROXY:-} ${ALL_PROXY:-}" in
        *127.0.0.1:11081*|*localhost:11081*|*127.0.0.1:1088*|*localhost:1088*|*10.201.0.2:1080*|*127.0.0.1:1085*|*localhost:1085*|*127.0.0.1:1086*|*localhost:1086*|*127.0.0.1:1090*|*localhost:1090*|*127.0.0.1:1055*|*localhost:1055*|*127.0.0.1:1056*|*localhost:1056*|*127.0.0.1:1065*|*localhost:1065*)
            return 1
            ;;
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
opencode() {
    local bin
    bin=$(_willma_external_bin opencode) || { printf 'opencode: not found on PATH\n' >&2; return 127; }
    willma-run "$bin" "$@"
}
hermes() {
    local bin
    bin=$(_willma_external_bin hermes) || { printf 'hermes: not found on PATH\n' >&2; return 127; }
    willma-run "$bin" "$@"
}
