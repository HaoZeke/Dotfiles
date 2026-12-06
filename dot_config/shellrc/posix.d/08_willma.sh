# shellcheck shell=bash
# Willma-backed agents get the key from pass at launch, in memory only.
# omp resolves models.yml `apiKey: "!willma-key"` itself; the wrapper adds the
# mnemopi embedding key through a --config overlay read from a pipe, because
# that setting is a literal string and cannot run a command.
_willma_external_bin() {
    if [ -n "${ZSH_VERSION:-}" ]; then
        whence -p "$1"
    else
        type -P "$1"
    fi
}
omp() {
    local k
    k=$(willma-key) || { command omp "$@"; return; }
    command omp --config <(printf 'mnemopi:\n  embeddingApiKey: "%s"\n' "$k") "$@"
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
