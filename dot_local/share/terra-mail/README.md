# Mail server installation and recovery

The system installer runs only on the configured mail host.

| Path | Sensitivity | Management |
|------|-------------|------------|
| `dovecot/local.conf`, `dovecot/dovecot.conf` | No passwords | The installer checks both files before writing either one. |
| `~/.config/systemd/user/davmail@.service` | Safe | Hostname-gated tmpl |
| `~/.config/davmail/*.properties` | Sensitive | **nimvault** + gitignore |
| `~/.config/davmail/*.token` | Secret | Host-local only; gitignored; do **not** nimvault |
| `/etc/dovecot/ssl-key.pem` | Secret | Generated on host if missing; never in git |
| `/etc/dovecot/ssl-cert.pem` | Public | Optional copy in `dovecot/ssl-cert.pem` |

On a replacement host, restore the private settings and run
`nimvault unseal` in the source directory before applying the configuration.

## Keeping local mail folders visible

The installer keeps a file when it starts with the full managed text.
This preserves extra namespaces at the end of the installed file. When
both files and the certificate pair are in place, an active IMAP service
keeps running. The separate user services still receive their usual setup.
Only the current mail gateway starts from its sealed settings.

For a replacement, every installed namespace must still appear verbatim
in the proposed file. If a check fails, compare both files locally. Keep
the mailbox paths, prefixes and storage settings intact. Nested or unnamed
namespaces need manual review. Keep private mappings out of version control.

Pass `--check` to the rendered installer to see the two file decisions
without writing files or contacting the service manager. A file decision
does not verify authentication or the contents of a mailbox.

When restoring a server, recover the host configuration from its protected
backup before applying the shared settings. An installation from the
shared files alone lacks site-specific folders.
