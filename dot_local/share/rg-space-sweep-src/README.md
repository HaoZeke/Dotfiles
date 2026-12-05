# rg-space-sweep

`rg-space-sweep` reports and removes rebuildable cache and build directories
under `$HOME`. It is installed by chezmoi from this source tree with:

```bash
cargo install --path "$HOME/.local/share/rg-space-sweep-src" --root "$HOME/.local" --force --locked
```

## Category Sets

The default category profile is:

```text
rust python tox
```

`all` expands the target set to:

```text
rust python tox pixi venv js go java native
```

Category sets map to rebuildable directories only. The cleaner refuses unexpected
paths and will not remove `$HOME`, `.local/bin`, or `.cargo/bin`.

`native` recognizes generated Meson and CMake build trees independently of
their directory names. Meson requires `meson-private/coredata.dat` and
`meson-info/meson-info.json`; CMake requires `CMakeCache.txt` and `CMakeFiles`.
Nested candidates are counted once. Project scans include `~/wt`,
`~/var/scratch`, and `~/build` as well as the source checkout roots.

`scratch` is the dated month directories under `~/var/scratch`. A child of
`~/var/scratch/YYYY-MM` is reclaimable once that month is over, unless the
child itself was touched this month or anything inside it is newer than the
start of this month. The current month is never a candidate. Those copies
stay eligible when they contain a Git checkout. `all` includes `scratch`;
`default` does not.

Cleanup verifies the recorded source/build relationship, refuses a build tree
that contains its source, and checks Git tracking. Tracked files, nested
repositories, broken worktree metadata, and unreadable metadata prevent
cleanup. A genuinely unversioned generated tree is eligible when its source
and build locations are independently established. Reports and dry runs do
not require successful cleanup inspection and never invoke the trash tool.

`clean --yes` and `auto-clean` reclaim disk space through `rtrash`. Each
artifact enters a fresh, private trash directory on its own filesystem;
only that operation's isolated directory is then purged. Existing home and
volume trash entries are untouched. This purge is permanent, preserving the
cleanup command's disk-reclamation semantics. The displayed free-space
change is measured from the filesystem, not inferred from candidate sizes.

Cleanup requires `git`, `lsof`, and `rtrash`; remote native-build validation
also requires `python3`. The executable resolver accepts `rtrash` on `PATH`
or the existing `~/.local/bin/rtrash`. No package is installed automatically.
Open files, running executables, active working directories, and inspection
errors prevent cleanup. The checks run at the cleanup decision, including
after candidate sizing. `--min-age-days` applies to project artifacts on
both local and remote targets; fixed shared caches retain their separate
age policy. Age alone does not establish that a tree is unused.

Remote profiles use their existing `exclude` or `prune` paths to protect
artifacts reserved by queued jobs or otherwise retained without open handles.
An excluded path protects both its descendants and any candidate containing
it. A filesystem mount point, including a nested bind mount, is never moved
into the temporary trash scope. Unreadable or malformed mount information
prevents cleanup. Inherited Git locator variables cannot redirect the
tracking inspection to a different repository or index.

## Local Default Profile

Use the local profile for day-to-day workstation cleanup.

Always inspect first:

```bash
rg-space-sweep report default
rg-space-sweep clean --dry-run default
```

Run the destructive pass only after the dry-run output looks correct:

```bash
rg-space-sweep clean --yes default
```

For low-space automation, the user service uses the broader profile and only
fires when `$HOME` free space is below the configured threshold:

```bash
rg-space-sweep auto-clean --min-free-gb 10 all
```

`auto-clean` implies `--yes` when the threshold is crossed, so use `report` and
`clean --dry-run` for manual inspection before relying on the timer.

## Remote Machine Profiles

Remote machine cleanup is controlled from the local `rg-space-sweep` binary. The
remote host only needs SSH, `bash`, `find`, `du`, `awk`, `sort`, and standard
coreutils; it does not need `rg-space-sweep` installed.

`cosmolab` and `rg.cosmolab` are built-in aliases for the disposable
`rg.cosmolab` build and deployment host.

Inspect first:

```bash
rg-space-sweep target list
rg-space-sweep target show rg.cosmolab
rg-space-sweep target check rg.cosmolab
rg-space-sweep pressure --target rg.cosmolab
rg-space-sweep report --target rg.cosmolab --limit 20 all
rg-space-sweep clean --target rg.cosmolab --dry-run all
```

Clean only after reviewing the dry-run output:

```bash
rg-space-sweep clean --target rg.cosmolab --yes all
```

Use `all` on `rg.cosmolab` because remote build hosts accumulate Rust targets,
Python caches, tox environments, pixi/rattler caches, virtual environments, and
JavaScript cache directories from mixed workloads.

Use `--json` with `target list`, `target show`, `target check`, `pressure`,
`report`, or `clean --dry-run` when another tool needs stable output.

The default target config path is `~/.config/rg-space-sweep/targets.toml`;
`--target-config PATH` overrides it. The built-in `rg.cosmolab` target uses
SSH-via-GSocket so it can work without the VPN route. Store the GSocket secret
in a file with strict permissions; do not put raw secrets in TOML, shell
history, or repository files. `rg-space-sweep` checks for a local `gs-netcat`
binary and a private secret file before using the GSocket transport, and retries
transient SSH transport exit 255 up to three times. The remote GSocket listener
is managed by the cosmolab CLI, not by `rg-space-sweep`:

```bash
install -d -m 700 ~/.config/cosmolab/gsocket
gs-netcat -g > ~/.config/cosmolab/gsocket/rg.cosmolab.secret
chmod 600 ~/.config/cosmolab/gsocket/rg.cosmolab.secret

cosmolab gsocket setup --secret-file ~/.config/cosmolab/gsocket/rg.cosmolab.secret --install-local-gs-netcat --yes
cosmolab gsocket status
cosmolab gsocket space-sweep-config --secret-file ~/.config/cosmolab/gsocket/rg.cosmolab.secret
```

```toml
[targets."rg.cosmolab"]
host = "rg.cosmolab"
user = "goswami"
home = "/home/goswami"
runner = "gsocket"
gsocket_secret_file = "/home/rgoswami/.config/cosmolab/gsocket/rg.cosmolab.secret"
roots = ["/home/goswami"]
prune = ["/home/goswami/Git/.archive"]
exclude = ["/home/goswami/.cache/keep"]
categories = ["python", "rust", "tox"]
min_free_gb = 200
snapshots = false
```

Then run:

```bash
rg-space-sweep target check rg.cosmolab
rg-space-sweep report --target rg.cosmolab
rg-space-sweep clean --target rg.cosmolab --dry-run
```

`target show --json rg.cosmolab` includes non-secret connection metadata such as
the effective SSH target, SSH config path, configured roots, categories, and
whether a GSocket secret path is configured. Remote `report --json` and
`clean --dry-run --json` include per-category `totals`, `top_paths`, and the
same `grand_total_bytes`/`matched_paths` fields as local reports.

## Snapshots

Snapshot cleanup is local-only. It inspects `/.snapshots`, writes a root-only
Btrfs cleanup script, and prints the `sudo bash <path>` command to run on the
same machine:

```bash
rg-space-sweep snapshots
sudo bash /run/user/"$(id -u)"/rg-space-sweep/btrfs-snapshot-cleanup.sh
```

The standard snapshot script keeps the newest dated `@` and `@home` snapshot and
deletes older dated pairs. If that plan reports zero deletes and space is still
tight, generate the aggressive variant:

```bash
rg-space-sweep snapshots --aggressive
sudo bash /run/user/"$(id -u)"/rg-space-sweep/btrfs-snapshot-cleanup.sh
```

Do not run snapshot mode as part of cosmolab cleanup. The expected cosmolab
filesystem is ext4 with no Btrfs snapshot tree, so `rg-space-sweep snapshots`
has no useful remote action there and should report no dated snapshots under
`/.snapshots`.
