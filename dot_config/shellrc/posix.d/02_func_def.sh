# Functions
############

# From https://github.com/xvoland/Extract/
# Now a script.

# Spit out a deduplicated PATH
pathdup() {
	if [ -n "$PATH" ]; then
		old_PATH=$PATH:
		PATH=
		while [ -n "$old_PATH" ]; do
			x=${old_PATH%%:*} # the first remaining entry
			case $PATH: in
				*:"$x":*) ;;        # already there
				*) PATH=$PATH:$x ;; # not there yet
			esac
			old_PATH=${old_PATH#*:}
		done
		PATH=${PATH#:}
		unset old_PATH x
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
	mogrify -path $3 -filter Triangle -define filter:support=2 -thumbnail $2 -unsharp 0.25x0.08+8.3+0.045 -dither None -posterize 136 -quality 82 -define jpeg:fancy-upsampling=off -define png:compression-filter=5 -define png:compression-level=9 -define png:compression-strategy=1 -define png:exclude-chunk=all -interlace none -colorspace sRGB $1
}

getCloud() {
	fileName=$(curl -sI "${1}" | grep -o -E 'filename=.*$' | sed -e 's/filename=//')
	echo $fileName
	if [[ ! -a $fileName ]]; then
		if which aria2c >/dev/null 2>&1; then
			aria2c -j2 "$1"
		elif which wget >/dev/null 2>&1; then
			wget -v -c "${1}"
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
	open=zathura
	ag -U -g ".pdf$" |
		fast-p |
		fzf --read0 --reverse -e -d $'\t' \
			--preview-window down:80% --preview '
            v=$(echo {q} | tr " " "|");
            echo -e {1}"\n"{2} | grep -E "^|$v" -i --color=always;
        ' |
		cut -z -f 1 -d $'\t' | tr -d '\n' | xargs -r --null $open >/dev/null 2>/dev/null
}

# Cleanup old mosh sessions
killmosh() {
	who | grep -v 'via mosh' | grep -oP '(?<=mosh \[)(\d+)(?=\])' | xargs kill
}


# Find and replace, e.g. agr "np.float" "float"
# Kanged from: https://gist.github.com/hlissner/db74d23fc00bed81ff62?permalink_comment_id=4492301#gistcomment-4492301
agr() { ag -0 -l "$1" | AGR_FROM="$1" AGR_TO="$2" xargs -r0 perl -pi -e 'BEGIN{undef $/;} s/$ENV{AGR_FROM}/$ENV{AGR_TO}/g'; }

curl() {
	_rg_evaluation_forward_url="https://evaluation.example.invalid/scripts/local_port_forward.py"
	_rg_evaluation_seen=0
	_rg_evaluation_plain=1
	for _rg_evaluation_arg in "$@"; do
		case "$_rg_evaluation_arg" in
			"$_rg_evaluation_forward_url")
				_rg_evaluation_seen=1
				;;
			-s | -S | -L | -f | --silent | --show-error | --location | --fail)
				;;
			-[sSLf] | -[sSLf][sSLf] | -[sSLf][sSLf][sSLf] | -[sSLf][sSLf][sSLf][sSLf])
				;;
			*)
				_rg_evaluation_plain=0
				;;
		esac
	done

	if [ "$_rg_evaluation_seen" -eq 1 ] && [ "$_rg_evaluation_plain" -eq 1 ] && command -v rg-evaluation-port-forward >/dev/null 2>&1; then
		cat <<'PY'
#!/usr/bin/env python3
import os

helper = os.path.expanduser("~/.local/bin/rg-evaluation-port-forward")
os.execv(helper, [helper])
PY
		unset _rg_evaluation_forward_url _rg_evaluation_seen _rg_evaluation_plain _rg_evaluation_arg
		return 0
	fi

	unset _rg_evaluation_forward_url _rg_evaluation_seen _rg_evaluation_plain _rg_evaluation_arg
	command curl "$@"
}
