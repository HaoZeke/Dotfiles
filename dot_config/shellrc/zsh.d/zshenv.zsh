# Completion

zmodload -i zsh/complist

# autoload
autoload -Uz run-help
autoload -Uz add-zsh-hook
autoload -Uz colors && colors
# compinit -u rebuilds and re-verifies the dump: 36-48 ms. -C trusts what is
# already there and takes 26-28 ms. Run the full one when the dump is missing
# or more than 24 hours old, and trust it for every shell in between.
autoload -Uz compinit
_zcompdump="${ZDOTDIR:-$HOME}/.zcompdump"
# Evaluate the glob qualifier outside `[[ ... ]]`: inside `[[ ]]` zsh does not
# expand filename globs, so `-n $_zcompdump(#qN.mh+24)` was always true and ran
# full `compinit -u` + `compaudit` on every startup.
_zcompdump_stale=($_zcompdump(N.mh+24))
if [[ ! -s "$_zcompdump" || ${#_zcompdump_stale} -gt 0 ]]; then
    compinit -u -d "$_zcompdump"
else
    compinit -C -d "$_zcompdump"
fi
unset _zcompdump_stale
if [[ -s "$_zcompdump" && ( ! -s "${_zcompdump}.zwc" || "$_zcompdump" -nt "${_zcompdump}.zwc" ) ]]; then
    zcompile "$_zcompdump" &!
fi
unset _zcompdump
autoload -Uz is-at-least
zstyle ':completion:*' menu select

# Options
unsetopt menu_complete # do not autoselect the first completion entry
unsetopt flowcontrol
unsetopt nomatch # fixes rake completions https://thoughtbot.com/blog/how-to-use-arguments-in-a-rake-task

setopt auto_cd
setopt multios
setopt prompt_subst        # for prompt setups
setopt interactivecomments # recognize comments
setopt auto_menu           # show completion menu on successive tab press
setopt complete_in_word
setopt always_to_end
setopt append_history
setopt extended_history
setopt hist_expire_dups_first
setopt hist_ignore_dups  # ignore duplicate command history entries
setopt hist_ignore_space # omit commands prefixed with a space
setopt hist_verify
setopt inc_append_history
setopt share_history     # share command history data

# should this be in keybindings?
bindkey -M menuselect '^o' accept-and-infer-next-history
zstyle ':completion:*:*:*:*:*' menu select

# case insensitive (all), partial-word and substring completion
if [[ "$CASE_SENSITIVE" = true ]]; then
	zstyle ':completion:*' matcher-list 'r:|=*' 'l:|=* r:|=*'
else
	if [[ "$HYPHEN_INSENSITIVE" = true ]]; then
		zstyle ':completion:*' matcher-list 'm:{a-zA-Z-_}={A-Za-z_-}' 'r:|=*' 'l:|=* r:|=*'
	else
		zstyle ':completion:*' matcher-list 'm:{a-zA-Z}={A-Za-z}' 'r:|=*' 'l:|=* r:|=*'
	fi
fi
unset CASE_SENSITIVE HYPHEN_INSENSITIVE

zstyle ':completion:*' list-colors ''
zstyle ':completion:*:*:kill:*:processes' list-colors '=(#b) #([0-9]#) ([0-9a-z-]#)*=01;34=0=01'

if [[ "$OSTYPE" = solaris* ]]; then
	zstyle ':completion:*:*:*:*:processes' command "ps -u $USER -o pid,user,comm"
else
	zstyle ':completion:*:*:*:*:processes' command "ps -u $USER -o pid,user,comm -w -w"
fi

# disable named-directories autocompletion
zstyle ':completion:*:cd:*' tag-order local-directories directory-stack path-directories

# Use caching so that commands like apt and dpkg complete are useable
: "${ZSH_CACHE_DIR:=${XDG_CACHE_HOME:-$HOME/.cache}/zsh/zcompcache}"
[[ -d "$ZSH_CACHE_DIR" ]] || mkdir -p "$ZSH_CACHE_DIR"
zstyle ':completion::complete:*' use-cache 1
zstyle ':completion::complete:*' cache-path "$ZSH_CACHE_DIR"

# Don't complete uninteresting users
zstyle ':completion:*:*:*:users' ignored-patterns \
	adm amanda apache at avahi avahi-autoipd beaglidx bin cacti canna \
	clamav daemon dbus distcache dnsmasq dovecot fax ftp games gdm \
	gkrellmd gopher hacluster haldaemon halt hsqldb ident junkbust kdm \
	ldap lp mail mailman mailnull man messagebus mldonkey mysql nagios \
	named netdump news nfsnobody nobody nscd ntp nut nx obsrun openvpn \
	operator pcap polkitd postfix postgres privoxy pulse pvm quagga radvd \
	rpc rpcuser rpm rtkit scard shutdown squid sshd statd svn sync tftp \
	usbmux uucp vcsa wwwrun xfs '_*'

# ... unless we really want to.
zstyle '*' single-ignored show

# History

# Show history
case $HIST_STAMPS in
"mm/dd/yyyy") alias history='fc -fl 1' ;;
"dd.mm.yyyy") alias history='fc -El 1' ;;
"yyyy-mm-dd") alias history='fc -il 1' ;;
*) alias history='fc -l 1' ;;
esac

# Command history configuration
if [ -z "$HISTFILE" ]; then
	HISTFILE=$HOME/.zsh_history
fi
# History size in memory
export HISTSIZE=10000
# The number of histsize
export SAVEHIST=1000000
# The size of asking history
export LISTMAX=50
# Do not add in root
if [[ $UID == 0 ]]; then
	unset HISTFILE
	export SAVEHIST=0
fi

# available $INTERACTIVE_FILTER
export INTERACTIVE_FILTER="fzf:peco:percol:gof:pick"

bindkey '\ew' kill-region # [Esc-w] - Kill from the cursor to the mark

# From https://github.com/bunnyfly/dotfiles/blob/master/zshrc
# bindkey -v # Use vim key bindings

if [ -f ~/.zshColemak ]; then
	. ~/.zshColemak
fi
