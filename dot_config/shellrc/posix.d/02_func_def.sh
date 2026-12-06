# shellcheck shell=bash
# Functions
############

# From https://github.com/xvoland/Extract/
# Now a script.

# Deduplicate PATH in place (delegates to associative-array dedup_path when loaded)
pathdup() {
	if command -v dedup_path >/dev/null 2>&1; then
		dedup_path
		return 0
	fi
	if [ -n "${PATH:-}" ]; then
		local old_path="$PATH:" new_path="" x
		while [ -n "$old_path" ]; do
			x=${old_path%%:*}
			case ":$new_path:" in
				*":$x:"*) ;;
				*) new_path="${new_path:+$new_path:}$x" ;;
			esac
			old_path=${old_path#*:}
		done
		PATH="$new_path"
		export PATH
	fi
}

# Calibre Upgrade
caliup() (
	set -e
	_installer=$(mktemp /tmp/calibre-install.XXXXXX)
	trap 'rm -f "$_installer"' EXIT HUP INT TERM
	wget -nv -O "$_installer" https://download.calibre-ebook.com/linux-installer.sh
	sudo sh "$_installer"
)

# Transfer.sh is dead, switched hosts
transfer() {
	# check arguments
	if [ $# -eq 0 ]; then
		echo "No arguments specified." >&2
		echo "Usage:" >&2
		echo "  transfer <file|directory>" >&2
		echo "  ... | transfer <file_name>" >&2
		return 1
	fi

	# upload stdin or file
	if tty -s; then
		file="$1"
		if [ ! -e "$file" ]; then
			echo "$file: No such file or directory" >&2
			return 1
		fi

		file_name=$(basename "$file" | sed -e 's/[^a-zA-Z0-9._-]/-/g')

		# upload file or directory
		if [ -d "$file" ]; then
			# transfer directory
			file_name="$file_name.zip"
			(cd "$file" && zip -r -q - .) | curl --progress-bar --upload-file "-" "https://filepush.co/upload/$file_name" | tee /dev/null
		else
			# transfer file
			cat "$file" | curl --progress-bar --upload-file "-" "https://filepush.co/upload/$file_name" | tee /dev/null
		fi
	else
		# transfer pipe
		file_name=$1
		curl --progress-bar --upload-file "-" "https://filepush.co/upload/$file_name" | tee /dev/null
	fi
}

# Image resizer
smartresize() {
	mogrify -path "$3" -filter Triangle -define filter:support=2 -thumbnail "$2" -unsharp 0.25x0.08+8.3+0.045 -dither None -posterize 136 -quality 82 -define jpeg:fancy-upsampling=off -define png:compression-filter=5 -define png:compression-level=9 -define png:compression-strategy=1 -define png:exclude-chunk=all -interlace none -colorspace sRGB "$1"
}

getCloud() {
	local fileName
	fileName=$(curl -sI "${1}" | grep -o -E 'filename=.*$' | sed -e 's/filename=//' | tr -d '\r"')
	printf '%s\n' "$fileName"
	if [ -z "$fileName" ] || [ ! -e "$fileName" ]; then
		if command -v aria2c >/dev/null 2>&1; then
			aria2c -j2 "$1"
		elif command -v wget >/dev/null 2>&1; then
			wget --trust-server-names -v -c "${1}"
		else
			curl -L -J -O "${1}" --progress-bar
		fi
	else
		echo "This file already exists."
	fi
}

# Fuzzy string search from https://github.com/NicolaiRuckel/dotfiles/blob/master/zshrc
fif() {
	if [ ! "$#" -gt 0 ]; then
		echo "Need a string to search for!"
		return 1
	fi
	rg --files-with-matches --no-messages "$1" | fzf --preview "highlight -O ansi -l {} 2> /dev/null | rg --colors 'match:bg:yellow' --ignore-case --pretty --context 10 '$1' || rg --ignore-case --pretty --context 10 '$1' {}"
}

# Modified fast-p (https://github.com/bellecp/fast-p)
pf() {
	local open=zathura
	{ if command -v rg >/dev/null 2>&1; then rg --files --no-ignore -g '*.pdf'; else ag -U -g ".pdf$"; fi; } |
		fast-p |
		fzf --read0 --reverse -e -d $'\t' \
			--preview-window down:80% --preview '
            v=$(echo {q} | tr " " "|");
            echo -e {1}"\n"{2} | grep -E "^|$v" -i --color=always;
        ' |
		cut -z -f 1 -d $'\t' | tr -d '\n' | xargs -r --null "$open" >/dev/null 2>/dev/null
}

# Cleanup old mosh sessions
killmosh() {
	who | grep -v 'via mosh' | grep -oP '(?<=mosh \[)(\d+)(?=\])' | xargs -r kill
}


# Find and replace across matching files, e.g. agr "np.float" "float"
agr() {
	if command -v rg >/dev/null 2>&1; then
		rg -0 -l -- "$1" | AGR_FROM="$1" AGR_TO="$2" xargs -r0 perl -pi -e 'BEGIN{undef $/;} s/$ENV{AGR_FROM}/$ENV{AGR_TO}/g'
	else
		ag -0 -l "$1" | AGR_FROM="$1" AGR_TO="$2" xargs -r0 perl -pi -e 'BEGIN{undef $/;} s/$ENV{AGR_FROM}/$ENV{AGR_TO}/g'
	fi
}

# Load EESSI from the system CernVM-FS mount: `eessi [VERSION]`.
# Prefers the Lmod init for the running shell and falls back to init/bash.
eessi() {
	_eessi_root="/cvmfs/software.eessi.io/versions/${1:-${EESSI_VERSION:-2025.06}}/init"
	if [ ! -d "$_eessi_root" ]; then
		echo "eessi: $_eessi_root is not mounted (systemctl status cvmfs-eessi)" >&2
		unset _eessi_root
		return 1
	fi
	_eessi_shell=bash
	[ -n "${ZSH_VERSION:-}" ] && _eessi_shell=zsh
	if [ -r "$_eessi_root/lmod/$_eessi_shell" ]; then
		# shellcheck source=/dev/null
		. "$_eessi_root/lmod/$_eessi_shell"
	else
		# shellcheck source=/dev/null
		. "$_eessi_root/bash"
	fi
	unset _eessi_root _eessi_shell
}
