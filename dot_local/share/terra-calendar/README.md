# Terra calendar hub (RustiCal)

Single Rust CalDAV/CardDAV binary on Terra (`rgam5terra`).

- Binary: `~/.local/bin/rustical` (built from `github.com/lennart-k/rustical`)
- Config: `~/.config/rustical/config.toml` (loopback `127.0.0.1:4000`)
- DB: `~/.local/share/rustical/db.sqlite3`
- Secrets (host-local, never commit): `frontend.password`, `app-token.evolution`
- Laptop tunnel: `terra-caldav-tunnel.service` -> `localhost:4000`
- Status: `terra-calendar-status`

Evolution: CalDAV URL `http://127.0.0.1:4000/caldav`, user = local account name,
password = app token (not frontend password).
