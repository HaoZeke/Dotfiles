# A fixed PATH for everything run through sudo. Every script that writes a
# NOPASSWD rule includes this first.
#
# Without secure_path, sudo hands the caller's PATH to the command. A helper
# that starts with "#!/usr/bin/env bash" or calls a tool by its bare name then
# takes both from the caller, so a rule for one helper with fixed arguments is
# not as narrow as it reads. Pinning PATH inside the helpers does not cover the
# interpreter lookup, nor packaged ones such as tlp. The default sudoers file
# enables the option since sudo 1.9.16; an older /etc/sudoers never got it.
rg_sudo_secure_path() {
    local dest=/etc/sudoers.d/00-rg-secure-path tmp
    local -a root=()
    [ "$(id -u)" -eq 0 ] || root=(sudo)
    tmp="$(mktemp)"
    cat >"$tmp" <<'EOF'
# Managed by dotfiles (the shared text sudo-secure-path.sh).
# Commands run through sudo do not search the caller's PATH.
Defaults secure_path="/usr/local/sbin:/usr/local/bin:/usr/bin"
EOF
    if ! "${root[@]}" cmp -s "$tmp" "$dest"; then
        "${root[@]}" visudo -cf "$tmp" >/dev/null
        "${root[@]}" install -D -m 0440 -o root -g root "$tmp" "$dest"
        echo "chezmoi: updated $dest"
    fi
    unlink "$tmp"
    # A file read later can set the option again: ask sudo what it applies.
    case "$(sudo -l)" in
        *secure_path=*) ;;
        *)
            echo "chezmoi: sudo still passes the caller's PATH on; not adding passwordless rules" >&2
            exit 1
            ;;
    esac
}
rg_sudo_secure_path
