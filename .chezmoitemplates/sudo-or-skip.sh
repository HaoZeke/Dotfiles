# Skip this script while sudo would ask for a password: an apply must neither
# hang on a prompt nor stop half way. A skipped script counts as done and runs
# again only when it changes, so leave a note. rg-root-files, which runs after
# every apply, repeats it and runs the script once sudo is ready.
rg_skipped="${XDG_STATE_HOME:-$HOME/.local/state}/rg-root-files/skipped/{{ . }}"
if ! sudo -n true 2>/dev/null; then
    mkdir -p "${rg_skipped%/*}"
    : >"$rg_skipped"
    echo "chezmoi: no cached sudo credentials; skipping {{ . }} (run: rg-net provision)" >&2
    exit 0
fi
[ ! -e "$rg_skipped" ] || unlink "$rg_skipped"
