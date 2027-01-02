# Terra buildbot

Hostname: **rgam5terra** only.

Safe: hzlinux profile, profile.d caches, optional borg system timer units (no passphrase),
sshd hardening drop-ins, nix.conf fragment.

Secrets: `~/.config/borgmatic/config.yaml` via **nimvault** (passphrase via `pass`, not git).

## Building

- Builds and tests run in Slurm, with `-c`, `--mem` and `-t`. Nothing limits
  the memory of a login shell.
- All jobs share about 34 GB of safe concurrent memory (Slurm advertises
  `RealMemory=53248` with a `slurmstepd.scope` `MemoryHigh=36864M` brake), so
  memory runs out long before the 32 threads do. `srun -c 4 --mem=4G -t 30
  rg-job-peak CMD` runs CMD and ends with the memory it held and the `--mem`
  to ask for next time. `rg-job-peak JOBID` reads a running job. Slurm keeps
  no accounting here, so `sacct` is empty.
- `rg-jobs.service` keeps the record instead: what every job asked for and
  what it held, refreshes `/tmp/rg-jobs-active-projects.tsv` for server-side
  serialization, and emits `terra.*` StatsD gauges to local Netdata (`:8125`).
  `zazu-agent` scrapes Netdata plus live Slurm, FireWorks, and tuning state.
  `rg-jobs` shows the running jobs and all kinds of jobs, `rg-jobs NAME` the
  last runs of one kind. `srun` and `sbatch` in `~/.local/bin` look into it,
  print one line when a request is far from what the job used before, and then
  run the real program.
- Same-project builds serialize one at a time across both `sbatch` and `srun`:
  `rg-slurm-front` on the client and `/etc/slurm-llnl/job_submit.lua`
  (`JobSubmitPlugins=lua`) on `slurmctld` resolve `project:<slug>` from
  `--comment`, `RG_PROJECT`, `WorkDir`, script text, or argv paths and chain
  matching non-light jobs with `afterany:`. Pass `--allow-concurrent` (or
  `RG_SLURM_ALLOW_CONCURRENT=1` / `--comment=allow-concurrent`) to opt out.
- `rg-terra-slurm-reaper` monitors idle core holders in warn-only mode by
  default (`REAPER_ALLOW_CANCEL=0`; `scontrol update job=ID comment=keep`
  exempts a job) and drains the node if heavy builds run outside Slurm.
- A job that calls `nix` only waits: `nix-daemon` builds outside the job
  cgroup, bounded by systemd (`MemoryHigh=10G`, `MemoryMax=14G`,
  `CPUQuota=1600%`). `rg-jobs` attributes daemon memory and CPU back to the
  calling job, so ask for that much in `--mem`. `rg-nix-slurm gc-safe` gates
  aged `nix-store --delete` on active `nix-daemon` workers rather than
  unrelated Slurm jobs.
- In its plan the queue keeps the whole machine for each waiting job. A later
  job starts early only when it fits beside the running ones and ends before
  the next planned start: small requests and short time limits start soonest.
- `gitlab-runner-slurm-exec` puts each stage of the documentation pipeline
  into such a job.

## Storage

- Push source, build definitions, and reproducibility manifests to their GitHub
  repositories. Keep canonical checkouts under `~/Git/Github`. Put additional
  checkouts under `~/wt/<repo>/<branch>` using Git worktrees.
- Publish model and dataset releases to their Hugging Face repositories. Send
  private archives to B2 when the project needs off-host retention and has
  budget for it. Verify the revision or object and record its checksum before
  approving removal of the local copy.
- Keep corpus inputs and working indexes on Terra when storage costs require
  it. Record the owner, local path, source revision, and rebuild or recovery
  instructions in the owning project's manifest. Treat
  `~/scratch/lexical-delta` as retained corpus storage. Put new local-only
  corpus data under `~/corpus/<project>`, outside disposable scratch.
- Place disposable work under `~/var/scratch/<YYYY-MM>/<slug>`. Use standard
  output names such as `target`, `build`, and `.venv` inside the checkout.
  Put the purpose of an additional checkout in its branch name.

## Build-tree and cache reuse

- Reuse the canonical checkout under `~/Git/Github` and its build tree across
  branch runs. Add a Git worktree under `~/wt/<repo>/<branch>` only when
  parallel runs need isolated trees, and remove it with `git worktree remove`
  once the branch lands.
- Do not clone or copy repositories into `~/var/scratch/` solely to build,
  test, or release them, and do not create per-job or per-commit `target/`,
  `.pixi/`, `.venv/`, or `node_modules/` directories.
- Do not share one mutable `CARGO_TARGET_DIR` or `CARGO_BUILD_BUILD_DIR` across
  concurrent divergent Git worktrees of the same repository (Cargo mtime
  freshness collisions can execute stale artifacts from another branch). Use
  `slurm-cargo --shared` only for serialized single-repo builds, and use
  `rg-cargo-shared reflink-seed` to seed isolated `target/` trees for parallel
  worktrees.
- Merge related topic branches onto `develop` and run one combined verification
  job instead of maintaining parallel build trees for each branch.
- Reuse the host's shared caches (`~/.cargo`, `~/.cache/kache` via `rg-kache`,
  `~/.cache/uv`, `~/.cache/rattler`, `~/.npm`). Do not set `UV_CACHE_DIR`,
  `PIXI_CACHE_DIR`, `RATTLER_CACHE_DIR`, `CARGO_HOME`, or `npm_config_cache`
  inside `~/var/scratch/`.
- Keep incremental compilation enabled for iterative builds in a canonical
  checkout. Set `CARGO_INCREMENTAL=0` on one-shot Slurm, release, or scratch
  builds so `target/*/incremental` is skipped and `kache` caches workspace
  crates cleanly.
- Remove temporary worktrees and scratch build outputs with `rtrash` once logs
  and artifacts are preserved.

## Job logging and provenance

- Wrap Slurm workloads with `rg-job-log` (or `bless` + `rfc9162-sidecar`
  directly) instead of leaving uncompressed `slurm-*.out` files scattered
  across scratch.
- `bless` writes a timestamped `.log.gz` and an unpacked binary Cap'n Proto
  `RunReceipt` (`*.capnp.bin`) recording `SlurmMeta`, child `MaxRSS`, exit code
  or signal, duration, redacted env var names, and FIPS 180-4 SHA-256 log
  digests, while forwarding `SIGTERM` to the child process group. Inspect
  receipts with `bless receipt <path.capnp.bin>` and logs with `bless ls` /
  `bless fetch`.
- `rfc9162-sidecar` (from `stackhands/rfc9162`) appends each finalized log and
  receipt into a content-addressed append-only RFC 9162 Merkle log
  (`<log-dir>/.sidecar/pack`) and signs a C2SP Ed25519 checkpoint when
  `~/.config/rfc9162/host.pem` is initialized via `rg-job-log keygen`. Verify
  anti-rollback extension with `rg-job-log verify --dir <dir> --since <note>`
  and export standalone proof packets with `rg-job-log prove`.
- For EasyBuild pipelines, pair `eb` with `eb-keep-logs failed` (captures
  failing session, command, and meson logs with `0600` `.licensed-logs`
  protection) and `eb-keep-logs rotate` to keep log trees bounded.

## Reclaiming space

The hourly `rg-space-sweep.timer` logs a cleanup preview and sweeps stale build
trees below 250 GiB free (with a 60 GiB cache floor). It applies a 14-day age
check to project build trees. Inspect its activity with
`journalctl --user -u rg-space-sweep.service` and use
`rg-space-sweep clean --dry-run --min-age-days 14 all` for a candidate list.

Review queued and running Slurm jobs and their inputs before approving manual
cleanup. A queued job can depend on a path with no open files. Review working
copies for unpublished commits and local changes, and confirm the remote
revision or object before retiring a checkout or archive. Show the concrete
paths, obtain approval, and use `rtrash` for manual removals. Check actual free
space with `df -h "$HOME"` because snapshots and shared extents can retain
blocks.

`/var/lib/builds/tmp` is disposable scratch with a seven-day tmpfiles policy.
Keep job inputs, corpus data, and release evidence in their project locations.
The legacy `hz-prune-weekly.timer` recursively purges old directories under
`/var/lib/builds` without checking Slurm. Retire that timer on Terra with
`sudo systemctl disable --now hz-prune-weekly.timer`. Package cache retention
has its own `paccache.timer`.
