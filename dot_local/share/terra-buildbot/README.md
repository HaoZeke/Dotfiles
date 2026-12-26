# Terra buildbot

Hostname: **rgam5terra** only.

Safe: hzlinux profile, profile.d caches, optional borg system timer units (no passphrase),
sshd hardening drop-ins, nix.conf fragment.

Secrets: `~/.config/borgmatic/config.yaml` via **nimvault** (passphrase via `pass`, not git).

## Building

- Builds and tests run in Slurm, with `-c`, `--mem` and `-t`. Nothing limits
  the memory of a login shell.
- All jobs share about 26 GB, so memory runs out long before the 32 threads
  do. `srun -c 4 --mem=4G -t 30 rg-job-peak CMD` runs CMD and ends with the
  memory it held and the `--mem` to ask for next time. `rg-job-peak JOBID`
  reads a running job. Slurm keeps no accounting here, so `sacct` is empty.
- `rg-jobs.service` keeps the record instead: what every job asked for, what
  it held, and how many processors it needed. `rg-jobs` shows the running jobs
  and all kinds of jobs, `rg-jobs NAME` the last runs of one kind. `srun` and
  `sbatch` in `~/.local/bin` look into it, say so when a request is far from
  what the job used before, and then run the real program.
- "Needed" is the smallest number of processors with which a run would have
  taken at most a tenth longer. Three runs of 30 seconds or more have to tell
  before a job is asked to take fewer.
- A job that calls `nix` only waits: the nix daemon builds outside of it, and
  no limit of the job holds there. The record adds what the daemon held for
  the job, so ask for that much to keep the memory free for it.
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

## Reclaiming space

The hourly `rg-space-sweep.timer` logs a cleanup preview below 250 GiB free.
It applies a 14-day age check to project build trees. Inspect its activity with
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
