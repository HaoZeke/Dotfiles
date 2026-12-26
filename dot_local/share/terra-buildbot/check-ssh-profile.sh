#!/usr/bin/env bash
# Ask the installed server parser to resolve the managed settings before
# permissive distribution defaults. No host key or running daemon is needed.
set -euo pipefail
export LC_ALL=C
cd -- "$(dirname -- "$0")/sshd_config.d"
for policy in 00-hardening.conf 99-hardening.conf; do
  actual=$(
    {
      cat "$policy" 30-user-env.conf
      printf '\nStrictModes no\nMaxAuthTries 60\nLoginGraceTime 120\n'
      printf 'AllowAgentForwarding yes\nPasswordAuthentication yes\nPermitRootLogin yes\n'
    } | /usr/bin/sshd -G -f /dev/stdin
  )
  while IFS= read -r setting; do
    if ! grep -Fixq "$setting" <<<"$actual"; then
      printf 'Unexpected SSH policy in %s. Expected %s\n' "$policy" "$setting" >&2
      exit 1
    fi
  done <<'SETTINGS'
StrictModes yes
MaxAuthTries 6
LoginGraceTime 30
AuthenticationMethods publickey
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
PermitRootLogin no
AllowAgentForwarding no
AllowTcpForwarding yes
GatewayPorts no
PermitTunnel no
X11Forwarding no
PermitUserEnvironment PATH,TMPDIR
SETTINGS
  printf '%s verified\n' "$policy"
done
