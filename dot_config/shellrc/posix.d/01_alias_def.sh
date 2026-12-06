# shellcheck shell=bash
# Aliases
###########

# -d, not -f: the target is a directory, and -f is false for one, so the guard
# never held and mkdir forked on every interactive shell.
if [ ! -d ~/blank ]; then
	mkdir -p ~/blank
fi

alias foldel='time rsync -avv --delete /home/$USER/blank/ '

# Copy anything [ command | copy ] across Wayland, X11, and macOS
if [ -n "${WAYLAND_DISPLAY:-}" ] && command -v wl-copy >/dev/null 2>&1; then
	alias copy='wl-copy'
elif [ -n "${DISPLAY:-}" ] && command -v xclip >/dev/null 2>&1; then
	alias copy='xclip -sel clip'
elif command -v pbcopy >/dev/null 2>&1; then
	alias copy='pbcopy'
fi

# Termbin (use to pipe output, eg. ls | tb)
alias tb="nc termbin.com 9999"

# Make directory
alias md='mkdir -p'

# Emacs: prefer the persistent daemon via emacsclient. First launch of
# the day starts the daemon (slow -- Doom init + native-comp); every
# subsequent window is instant.
#   e       GUI window attached to the daemon
#   ec      terminal (-nw) attached to the daemon
#   emacs   plain terminal Emacs (no daemon)
# -c  new frame, -a ''  auto-start daemon if not running, -n  don't
# wait for the frame to close before returning.
alias e='emacsclient -c -n -a ""'
alias ec='emacsclient -nw -a ""'
alias emacs='emacs -nw'

# Better ls
if command -v eza >/dev/null 2>&1; then
	alias ls=eza
elif command -v exa >/dev/null 2>&1; then
	alias ls=exa
fi

# Indian Time
alias indiaTime="TZ=Asia/Kolkata date +'Asia/Kolkata %a, %b %d, %Y %r'"

# gh CLI with Ruhi's credentials
alias gh-ruhi='GH_TOKEN=$(pass github/ruhi-pat) gh'

# safer deletions (prefer rtrash Rust CLI; fall back to trash/rmtrash)
if command -v rtrash >/dev/null 2>&1; then
	alias rm=rtrash
elif command -v trash >/dev/null 2>&1; then
	alias rm=trash
elif command -v rmtrash >/dev/null 2>&1; then
	alias rm=rmtrash
fi
