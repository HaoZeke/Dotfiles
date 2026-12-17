######################
# Activation Scripts #
######################

# Rust
#######

# Almost all of these are with cargo install blah blah
programs=(zoxide atuin starship)

# Cache the generated init instead of regenerating it per shell.
#
# `starship init bash` emits a stub whose only job is to run `starship init
# bash --print-full-init`, so the prompt costs two starship invocations before
# it draws anything: 5.4 ms and 6.4 ms measured under xtrace. Asking for the
# full init directly and keeping the result on disk removes both, and does the
# same for zoxide.
#
# The cache is rebuilt when the binary is newer than it, which is a builtin
# test. Steady state is a source with no fork at all.
_init_cache="${XDG_CACHE_HOME:-$HOME/.cache}/shell-init"

for prog in "${programs[@]}"; do
    _prog_bin=$(command -v "$prog") || continue
    _prog_cache="$_init_cache/$prog.bash"
    _starship_cfg="${STARSHIP_CONFIG:-$HOME/.config/starship.toml}"
    if [[ ! -s $_prog_cache || $_prog_bin -nt $_prog_cache || ${BASH_SOURCE[0]} -nt $_prog_cache \
          || ( $prog == starship && -f $_starship_cfg && $_starship_cfg -nt $_prog_cache ) ]]; then
        [[ -d $_init_cache ]] || mkdir -p "$_init_cache"
        case $prog in
            starship)
                # Bake the static continuation prompt at cache-build time and
                # replace `$(starship time)` forks with Bash 5+ EPOCHREALTIME
                # builtins (saves 2 starship forks on every interactive startup
                # and 2 more on every command prompt).
                _ps2=$(STARSHIP_SHELL=bash TERM=xterm-256color "$_prog_bin" prompt --continuation 2>/dev/null || printf '> ')
                printf -v _ps2_line 'PS2=%q' "$_ps2"
                "$_prog_bin" init bash --print-full-init | _PS2_LINE="$_ps2_line" awk '
                    /^[[:space:]]*STARSHIP_START_TIME=\$\(.*starship.* time\)$/ {
                        match($0, /^[[:space:]]*/)
                        pad = substr($0, 1, RLENGTH)
                        print pad "if [[ -n ${EPOCHREALTIME-} ]]; then _ss_t=${EPOCHREALTIME/./}; STARSHIP_START_TIME=${_ss_t%???}; else " substr($0, RLENGTH + 1) "; fi"
                        next
                    }
                    /^[[:space:]]*STARSHIP_END_TIME=\$\(.*starship.* time\)$/ {
                        match($0, /^[[:space:]]*/)
                        pad = substr($0, 1, RLENGTH)
                        print pad "if [[ -n ${EPOCHREALTIME-} ]]; then _ss_t=${EPOCHREALTIME/./}; STARSHIP_END_TIME=${_ss_t%???}; else " substr($0, RLENGTH + 1) "; fi"
                        next
                    }
                    /^PS2="\$\(.*starship.* prompt --continuation\)"$/ {
                        print ENVIRON["_PS2_LINE"]
                        next
                    }
                    { print }
                ' >|"$_prog_cache"
                unset _ps2 _ps2_line
                ;;
            atuin)
                # Avoid forking `atuin uuid` on every shell startup (~20-35ms)
                # and skip `stty -g` when stdin is not a TTY.
                "$_prog_bin" init bash | sed \
                    -e 's|^ATUIN_SESSION=$(atuin uuid)$|if [[ -r /proc/sys/kernel/random/uuid ]]; then read -r _atuin_u </proc/sys/kernel/random/uuid; ATUIN_SESSION="${_atuin_u//-/}"; unset _atuin_u; else ATUIN_SESSION=$(atuin uuid); fi|' \
                    -e 's|^ATUIN_STTY=$(stty -g)$|[[ -t 0 ]] \&\& ATUIN_STTY=$(stty -g)|' \
                    >|"$_prog_cache"
                ;;
            *) "$_prog_bin" init bash >|"$_prog_cache" ;;
        esac
    fi
    # shellcheck source=/dev/null
    source "$_prog_cache"
done
unset prog _prog_bin _prog_cache _init_cache _starship_cfg

# Emacs Stuff (cross platform)
# Local Variables:
# mode: shell-script
# End:
