#!/usr/bin/bash
# Exercise the rendered installer with an empty system and disposable mail files.
set -euo pipefail
[[ $# == 2 && -s $1 && -f $1 && ! -L $1 ]]
[[ $2 =~ ^[.a-zA-Z0-9_-]+(/[.a-zA-Z0-9_-]+)+$ && $2 != *..* ]]

tools=()
for name in bash awk cat chmod cmp cp grep install ln mkdir mv stat tail; do
    tools+=(--ro-bind "/usr/bin/$name" "/usr/bin/$name")
done

exec bwrap --die-with-parent --unshare-user --uid 0 --gid 0 --unshare-net \
    --unshare-pid --unshare-ipc --unshare-uts --hostname offline \
    --ro-bind /usr/lib /usr/lib --symlink usr/lib /lib --symlink usr/lib /lib64 \
    --symlink usr/bin /bin --tmpfs /usr/bin "${tools[@]}" \
    --dev /dev --proc /proc --tmpfs /etc --tmpfs /run --tmpfs /tmp --tmpfs /home \
    --ro-bind "$1" /installer --clearenv --setenv PATH /usr/bin --setenv HOME /home \
    --setenv LC_ALL C --chdir /tmp -- /usr/bin/bash -p -seu -- "$2" <<'TEST'
set -o pipefail
umask 077
[[ $UID == 0 && $HOSTNAME == offline && ! -e /run/systemd ]]
[[ ! -e /usr/bin/sudo && ! -e /usr/bin/systemctl && ! -e /etc/dovecot ]]
cat >/usr/bin/sudo <<'ROOT'
#!/usr/bin/bash -p
set -eu
case "$1" in
    -n) [[ $2 == true ]] ;;
    install|/bin/install|/bin/mkdir)
        echo "$1" >>/run/actions
        exec "$@" ;;
    *) exit 70 ;;
esac
ROOT
cat >/usr/bin/systemctl <<'MANAGER'
#!/usr/bin/bash -p
set -eu
case "$1" in
    --user) echo user >>/run/units ;;
    is-active) exit 0 ;;
    restart) [[ $2 == dovecot ]]; echo restart >>/run/actions ;;
    *) exit 71 ;;
esac
MANAGER
chmod 700 /usr/bin/sudo /usr/bin/systemctl

source_dir="$HOME/$1"
live=/etc/dovecot
mkdir -p "$source_dir" "$live"
echo certificate >"$live/ssl-cert.pem"
echo private >"$live/ssl-key.pem"
echo '!include_try local.conf' >main
cat >base <<'BASE'
ssl = yes
namespace inbox {
  inbox = yes
  mail_driver = maildir
  mail_path = ~/inbox
}
BASE
cat >extra <<'EXTRA'

namespace local_copy {
  prefix = local/
  separator = /
  list = yes
  subscriptions = yes
  mail_driver = maildir
  mail_path = ~/local
  mailbox_list_layout = fs
}
EXTRA
cat base extra >extended
cp main "$source_dir/dovecot.conf"
cp base "$source_dir/local.conf"
cp main "$live/dovecot.conf"
cp extended "$live/local.conf"

apply_mail() {
    : >/run/actions
    : >/run/units
    bash -p /installer >/run/log 2>&1
}

unchanged() {
    local before
    before=$(stat -c '%d:%i:%y' "$live/"*.conf)
    apply_mail
    cmp "$1" "$live/local.conf"
    cmp main "$live/dovecot.conf"
    [[ $(stat -c '%d:%i:%y' "$live/"*.conf) == "$before" ]]
    [[ ! -s /run/actions && -s /run/units ]]
    echo "ok $2"
}

refused() {
    if apply_mail; then echo "accepted $1" >&2; exit 1; fi
    [[ ! -s /run/actions && ! -s /run/units ]]
    cmp main "$live/dovecot.conf"
    echo "ok $1"
}

unchanged extended extension
cp base "$live/local.conf"
unchanged base identical

# An unrelated change to the main file must not be written on a refusal.
echo '# configuration change' >>"$source_dir/dovecot.conf"
cp extended "$live/local.conf"
echo '# shared change' >>"$source_dir/local.conf"
refused missing_namespace
cmp extended "$live/local.conf"
# Check a change inside a retained namespace, with no change to its name.
awk '{sub("~/local$", "~/other"); print}' extended >"$source_dir/local.conf"
refused changed_storage
cmp extended "$live/local.conf"
cp base "$source_dir/local.conf"
mv "$live/local.conf" "$live/original"
ln -s original "$live/local.conf"
refused symlink
[[ -L $live/local.conf ]]
cmp extended "$live/original"
mv "$live/local.conf" "$live/link"
ln -s missing "$live/local.conf"
refused dangling_link
[[ -L $live/local.conf && ! -e $live/missing ]]
mv "$live/local.conf" "$live/dangling"
cp base "$live/local.conf"
: >"$source_dir/local.conf"
refused empty_source
cmp base "$live/local.conf"

cp main "$source_dir/dovecot.conf"
cp extended "$source_dir/local.conf"
apply_mail
cmp extended "$live/local.conf"
[[ $(grep -cx restart /run/actions) == 1 && -s /run/units ]]
echo 'ok add_namespace'
awk '{sub("ssl = yes", "ssl = required"); print}' extended >"$source_dir/local.conf"
apply_mail
cmp "$source_dir/local.conf" "$live/local.conf"
[[ $(grep -cx restart /run/actions) == 1 && -s /run/units ]]
echo 'ok change_setting'
cp extended "$source_dir/local.conf"
mv "$live/local.conf" "$live/old_local"
mv "$live/dovecot.conf" "$live/old_main"
apply_mail
cmp main "$live/dovecot.conf"
cmp extended "$live/local.conf"
[[ $(grep -cx restart /run/actions) == 1 && -s /run/units ]]
echo 'ok fresh_install'
TEST
