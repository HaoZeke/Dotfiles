"""Foreground services for a scheduled job using the calling machine's files."""

import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import secrets
import select
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time


LIB = Path(__file__).resolve().parent
SFTP = Path("/usr/lib/ssh/sftp-server")
PROFILE = runpy.run_path(str(LIB / "profile.py"))
PROJECT = runpy.run_path(str(LIB / "project.py"))


def project_root(cwd):
    home = Path.home().resolve()
    # Never fall back to exporting the directory that holds all the projects.
    # A linked worktree can use a .git file, but its backing checkout stays out.
    root = next((p for p in (cwd, *cwd.parents) if p != home and p.is_relative_to(home)
                 and ((p / ".git").is_dir() or (p / ".git").is_file())), None)
    if root is None:
        raise ValueError("run --here inside one Git project under your home")
    protected = [home / "Mail", home / "Git/Private"]
    if (root.relative_to(home).parts[0].startswith(".") or root.name.startswith(".")
            or (root / ".git").is_symlink() or cwd.is_relative_to(root / ".git")
            or any(root.is_relative_to(p) or p.is_relative_to(root) for p in protected)):
        raise ValueError("choose a project outside private or configuration trees")
    if root.stat().st_uid != os.getuid():
        raise ValueError("the project must belong to the local user")
    return root


def project_history(profile, identity, paths):
    # Keep new history on this machine, separate from ordinary local sessions.
    # Replacing the checkout at the same path must not inherit its history.
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state")
    if not state.is_absolute() or state.resolve().is_relative_to(identity["root"]):
        raise ValueError("project history needs a separate local state directory")
    keys = ("root", "device", "inode", "host", "uid")
    key = json.dumps([identity[k] for k in keys]).encode()
    folder = state / "rg-remote-session" / profile / hashlib.sha256(key).hexdigest()[:24]
    mounts = {}
    for name in paths:
        path = folder / name
        path.mkdir(parents=True, mode=0o700, exist_ok=True)
        if (path.is_symlink() or path.stat().st_uid != os.getuid() or path.stat().st_mode & 0o077
                or not path.resolve().is_relative_to(state.resolve())):
            raise ValueError("project history must be private to the local user")
        mounts[name] = path
    return mounts


def file_server(root, tmp, readonly, history):
    # SFTP's starting directory by itself is not a confinement boundary.
    # Expose only the project and the runtime needed by the system server.
    user = tmp / "passwd"
    user.write_text(f"workspace:x:{os.getuid()}:{os.getgid()}::/work:/bin/sh\n")
    empty = tmp / "empty"
    empty.touch(mode=0o600)
    blank = tmp / "blank"
    blank.mkdir(mode=0o700)
    argv = [
        "systemd-socket-activate", "--inetd", "--accept", "--listen=" + str(tmp / "files"),
        "/usr/bin/bwrap", "--unshare-all", "--unshare-user", "--disable-userns",
        "--die-with-parent", "--new-session", "--clearenv", "--dev-bind", "/dev/null", "/dev/null",
        "--ro-bind", "/usr/lib", "/usr/lib", "--symlink", "usr/lib", "/lib",
        "--symlink", "usr/lib", "/lib64", "--ro-bind", str(user), "/etc/passwd",
        "--ro-bind" if readonly else "--bind", str(root), "/work",
    ]
    metadata = root / ".git"
    if metadata.is_dir() and not metadata.is_symlink():
        argv += ["--ro-bind", str(metadata), "/work/.git"]
    protected = [".git/config", ".git/hooks", ".git/credentials", ".git/config.worktree",
                 ".git-credentials", ".gitconfig", ".env", ".netrc", ".authinfo",
                 ".npmrc", ".pypirc", ".ssh", ".aws", ".gnupg", ".config", ".password-store",
                 ".docker", ".kube"]
    if metadata.is_file():
        protected = [".git", *[name for name in protected if not name.startswith(".git/")]]
    for name in [*protected, *(p.name for pattern in (".env.*", "*.key", "*.pem")
                               for p in root.glob(pattern))]:
        path = root / name
        if path.is_symlink() or metadata.is_symlink():
            raise ValueError("a protected project path is a symlink")
        if path.exists():
            argv += ["--ro-bind", str(blank if path.is_dir() else empty), "/work/" + name]
    for name, path in history.items():
        argv += ["--bind", str(path), "/history-" + name]
    argv += ["--chdir", "/work", "--", str(SFTP), "-e", "-d", "/work", "-u", "0077"]
    if readonly:
        argv.append("-R")
    return argv


@contextlib.contextmanager
def foreground(argv, **streams):
    process = subprocess.Popen(argv, **streams)
    try:
        yield process
    finally:
        if process.stdin:
            process.stdin.close()
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=4)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
        if process.stdout:
            process.stdout.close()


def wait_socket(path, proc):
    end = time.monotonic() + 12
    while not path.is_socket():
        if proc.poll() is not None or time.monotonic() >= end:
            raise ValueError(f"local {path.name} socket unavailable")
        time.sleep(0.03)


def tunnel_options(ssh):
    # Do not pick up a shared master, other forwards or extra environment.
    # The check command and the live run must validate the same alias.
    tunnel = ["ssh", "-a", "-x", "-T", "-S", "none", "-o", "ControlMaster=no",
              "-o", "ExitOnForwardFailure=yes", "-o", "BatchMode=yes",
              "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3"]
    resolved = subprocess.run([*tunnel, "-G", "--", ssh[-1]], check=True, text=True,
                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, timeout=15)
    if any(line.startswith(("localforward ", "remoteforward ", "dynamicforward ", "setenv "))
           for line in resolved.stdout.splitlines()):
        raise ValueError("choose an SSH alias without additional forwards or environment settings")
    return tunnel


def wait_for_exit(processes):
    # Sleep in the kernel while the client and its transports are idle.
    poll = select.poll()
    with contextlib.ExitStack() as stack:
        for process in processes:
            if process.poll() is not None:
                return
            fd = os.pidfd_open(process.pid)
            stack.callback(os.close, fd)
            poll.register(fd, select.POLLIN)
        poll.poll()


@contextlib.contextmanager
def connect(ssh, tunnel, remote, root, tmp, readonly, policy, history, restore):
    # A foreground owner for each socket limits the lifetime of the grant.
    with contextlib.ExitStack() as stack:
        files = stack.enter_context(foreground(
            file_server(root, tmp, readonly, history), stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        ))
        wait_socket(tmp / "files", files)
        services = [files]
        pairs = [(remote + "/files.sock", tmp / "files")]
        if policy:
            config = tmp / "broker.json"
            config.write_text(json.dumps(policy))
            socket_path = tmp / "proxy"
            broker = stack.enter_context(foreground(
                [LIB.parent.parent / "bin/rg-auth-inject-proxy", "serve", "--quiet", "--config",
                 config, "--workspace-socket", socket_path], stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
            ))
            wait_socket(socket_path, broker)
            services.append(broker)
            pairs.append((remote + "/net/proxy.sock", socket_path))

        forwards = []
        for dest, src in pairs:
            if len(os.fsencode(src)) >= 104 or len(os.fsencode(dest)) >= 104:
                raise ValueError("workspace socket path too long")
            forwards += ["-R", f"{dest}:{src}"]
        ready = " && ".join("test -S " + dest for dest, _ in pairs)
        link = stack.enter_context(contextlib.ExitStack())

        def forward():
            channel = link.enter_context(foreground(
                [*tunnel, *forwards, "--", ssh[-1], ready + " && echo connected && exec cat >/dev/null"],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            ))
            if not select.select([channel.stdout], [], [], 25)[0] or channel.stdout.readline() != b"connected\n":
                raise ValueError("SSH did not establish the private workspace sockets")
            return channel

        initial = forward()

        def run(argv):
            channel = initial
            restored = None
            with foreground(argv) as client:
                while True:
                    wait_for_exit([client, channel, *services])
                    if client.poll() is not None:
                        return client.returncode
                    if any(service.poll() is not None for service in services):
                        raise ValueError("a local workspace service stopped")
                    if channel.poll() is None:
                        continue
                    if restored and time.monotonic() - restored < 30:
                        raise ValueError("the workspace connection keeps dropping")
                    # Only replace the socket forwards. The running command,
                    # terminal and scheduler request are never replayed.
                    print("restoring the live file connection", file=sys.stderr, flush=True)
                    link.close()
                    restore()
                    channel = forward()
                    restored = time.monotonic()

        yield run


def stage(ssh, remote, tmp, settings, public, sshfs):
    net = tmp / "net"
    net.mkdir(mode=0o700)
    for name, material in public.items():
        (net / name).write_bytes(material)
    plan = tmp / "settings.json"
    plan.write_text(json.dumps(settings))
    sources = [LIB / "worker.py", sshfs, plan, net]
    subprocess.run(["rsync", "-a", "-e", shlex.join(ssh[:-2]), "--", *sources,
                    ssh[-1] + ":" + remote + "/"], stdin=subprocess.DEVNULL, check=True, timeout=45)


def existing(api, ssh, remote):
    # SSH can leave a stale Unix socket behind. Only the local holder of the
    # session lock can replace the endpoints for this particular mount.
    check = (
        f"set -eu; test -f {remote}/settings.json; "
        f"for p in {remote}/files.sock {remote}/net/proxy.sock; do "
        'if test -S "$p"; then rtrash put -f -- "$p" >/dev/null; fi; done'
    )
    api.probe([*ssh, check])


def cleanup(api, ssh, remote):
    # Never recurse into a live FUSE mount. An uncertain exit leaves the
    # directory intact until the session can be checked again.
    api.probe([*ssh, f"set -eu; test -r /proc/self/mountinfo; "
                     f"if grep -Fq ' {remote}/mount ' /proc/self/mountinfo; then exit 1; fi; "
                     f"if test -d {remote}; then rtrash put -rf -- {remote} >/dev/null; fi"])


def submit_command(remote, job, args):
    run = ["uv", "run", "--offline", "--no-project", "--", "python3", "-I",
           remote + "/worker.py", "job", *args.command]
    if args.peak:
        run.insert(0, "rg-job-peak")
    return 'export PATH="$HOME/.local/bin:$PATH" SLURM_EXIT_IMMEDIATE=75; exec ' + shlex.join(
        [*job, "--", *run]
    )


def runtime_checks(api, ssh, host, app):
    checks = api.preflight(host, '"$HOME"', "", "", False)
    checks += ('; test -w "/run/user/$(id -u)"; test -c /dev/fuse; '
               'for cmd in bwrap rg-job-peak uv rsync fusermount3 rtrash /usr/bin/script; do '
               'command -v "$cmd" >/dev/null || { echo "missing $cmd" >&2; exit 1; }; done')
    if app:
        for path in app["bind"]:
            checks += "; test -r " + api.directory_word(path)
        checks += "; test -x " + api.directory_word(app["program"])
    return api.workspace_probe(ssh, checks)


def interrupted(_signum, _frame):
    raise KeyboardInterrupt


def lock_record(record):
    handle = record.with_suffix(".lock").open("a")
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        handle.close()
        raise ValueError("a local client is still serving this terminal") from None
    return handle


def serve(api, args, profile, workspace, job, terminal, name, prefix, record):
    attach = args.resume is not None
    saved = json.loads(record.read_text()) if attach else None
    readonly = saved["readonly"] if attach else args.read_only
    cwd = Path(saved["cwd"]).resolve(strict=True) if saved else Path.cwd()
    root = project_root(cwd)
    directory = root.stat()
    app = workspace.get("application")
    use_app = saved["app"] if saved else bool(app and args.command and args.command[0] == app["alias"])
    app = app if use_app else None
    scope = ""
    project = None
    if app:
        commands = app.get("subcommands", {})
        if not isinstance(commands, dict):
            raise ValueError("invalid application subcommands")
        if saved:
            scope = saved["identity"].get("subcommand", "")
        elif len(args.command) > 1 and args.command[1] in commands:
            scope = args.command[1]
        if scope:
            service = dict(commands[scope])
            project = service.pop("project", None)
            if (not re.fullmatch(r"[a-z][a-z0-9_-]{0,31}", scope)
                    or set(service) != {"service", "hosts", "issuer"}):
                raise ValueError("invalid subcommand service")
            required = ("revision" in saved["identity"] if saved else
                        PROJECT["needs_project"](project, args.command[2:], args.check))
            if not required:
                project = None
            app = {**app, **service, "subcommand": scope}
            readonly = True
    host = workspace.get("hostname")
    target = workspace.get("target", host)
    if not host or not isinstance(target, str) or not api.SLUG_RE.fullmatch(target) or target.startswith("-"):
        raise ValueError("live mode requires an explicit hostname and valid terminal target")
    if args.dry_run:
        print(json.dumps({"host": host, "root": str(root), "cwd": str(cwd), "readonly": readonly,
                          "network": "local service" if app else "none", "terminal": name,
                          "submit": [] if attach or args.check else job}))
        return 0
    def project_files():
        if not project:
            return {}
        return PROJECT["published_project"](root, project, PROFILE["private_file"])

    checked = project_files()
    sshfs = Path(workspace.get("sshfs", "/usr/bin/sshfs")).expanduser()
    if not sshfs.is_absolute() or sshfs.name != "sshfs" or not all(
            shutil.which(p) for p in ("systemd-socket-activate", "/usr/bin/bwrap", str(SFTP),
                                      str(sshfs), "rsync")):
        raise ValueError("live mode needs the system file server, socket activation, bwrap, sshfs and rsync")
    ssh, _ = api.workspace_ssh(profile, False, False)
    tunnel = tunnel_options(ssh)
    host, uid, allocated, total, _ = runtime_checks(api, ssh, host, app)
    public, policy = {}, None
    settings = {"root": str(root), "cwd": str(cwd), "readonly": readonly, "uid": uid, "host": host}
    if app:
        if not all(shutil.which(path) for path in
                   ("node", "openssl", str(LIB.parent.parent / "bin/rg-auth-inject-proxy"))):
            raise ValueError("missing local application service or its runtime")
        settings["application"], public, policy = PROFILE["application"](api, args, profile, app)
        if checked:
            public.update(checked)
            settings["cwd"] = str(root)
            settings["application"]["files"][str(root / ".git/config")] = "project.config"
            settings["application"]["files"][project["trust_target"]] = "folder.toml"
        if readonly:
            settings["application"]["history"] = {}
    identity = {
        **settings, "app": use_app, "device": directory.st_dev, "inode": directory.st_ino,
        "target": target, "ssh": ssh[-1],
        "profile": hashlib.sha256(json.dumps(workspace, sort_keys=True).encode()).hexdigest(),
    }
    identity.pop("application", None)
    if scope:
        identity["subcommand"] = scope
    if checked:
        identity["revision"] = hashlib.sha256(b"\0".join(checked.values())).hexdigest()
    if saved and saved["identity"] != identity:
        raise ValueError("the session belongs to a different machine, profile or directory")
    token = saved["id"] if saved else secrets.token_hex(12)
    if not re.fullmatch(r"[a-f0-9]{24}", token):
        raise ValueError("invalid workspace identifier")
    remote = f"/run/user/{uid}/rg-live-{token}"

    def alive():
        return name is not None and name in api.terminal_list(terminal, target, prefix)

    def restore():
        if runtime_checks(api, ssh, host, app)[1] != uid or not os.path.samestat(root.stat(), directory):
            raise ValueError("the account or local directory changed")
        if app:
            _, material, rules = PROFILE["application"](api, args, profile, app)
            if ({**material, **project_files()}, rules) != (public, policy):
                raise ValueError("the application or project settings changed")
        existing(api, ssh, remote)

    if args.check:
        print(f"host {host}   live project {root}   Slurm allocated {allocated} of {total} MiB")
        print("network via local services" if app else "network off")
        if app:
            print("local account entry present for " + (scope or "default") + " (offline check)")
        if checked:
            print("trusted clean project matches its published branch")
        return 0
    if attach and not alive():
        cleanup(api, ssh, remote)
        record.unlink()
        raise ValueError("no live terminal with that name")
    if not attach and (alive() or (name and record.exists())):
        raise ValueError(f"terminal {name} already exists; use --resume {name}")

    with tempfile.TemporaryDirectory(dir=api.local_runtime_root(), prefix="live-") as tmp_name:
        tmp = Path(tmp_name)
        if attach:
            existing(api, ssh, remote)
        else:
            api.probe([*ssh, f"umask 077; mkdir -m 700 {remote}"])
        started = False
        try:
            if not attach:
                stage(ssh, remote, tmp, settings, public, sshfs)
            paths = settings.get("application", {}).get("history", {})
            history = project_history(args.profile, identity, paths) if paths else {}
            with connect(ssh, tunnel, remote, root, tmp, readonly, policy, history, restore) as run:
                if attach:
                    started = True
                    return run([terminal, "target", "attach", "--name", prefix + name,
                                "--shell", "/bin/false", target])
                submit = submit_command(remote, job, args)
                if name is None:
                    return run([*ssh, submit])
                with record.open("x") as handle:
                    json.dump({"id": token, "identity": identity, "cwd": str(cwd),
                               "readonly": readonly, "app": use_app}, handle)
                print(f"live project {root} on {host}; reconnect with --resume {name}",
                      file=sys.stderr, flush=True)
                started = True
                return api.launch_terminal(ssh, terminal, target, uid, prefix + name, submit, runner=run)
        finally:
            try:
                if not ((attach or started) and alive()):
                    cleanup(api, ssh, remote)
                    if started and name:
                        record.unlink(missing_ok=True)
            except (api.BridgeError, OSError, subprocess.SubprocessError):
                print(f"could not confirm workspace cleanup on {host} ({remote})", file=sys.stderr)


def run(api, args, profile, workspace, job, terminal, name, prefix):
    os.umask(0o077)
    signal.signal(signal.SIGHUP, interrupted)
    signal.signal(signal.SIGTERM, interrupted)
    try:
        runtime = api.local_runtime_root().parent
        if (not runtime.is_absolute() or runtime.is_symlink()
                or runtime.stat().st_uid != os.getuid() or runtime.stat().st_mode & 0o077):
            raise ValueError("live mode needs a private XDG_RUNTIME_DIR")
        base = api.local_state_dir(args.profile)
        record = base / ("live-" + (name or secrets.token_hex(12)) + ".json")
        with lock_record(record):
            try:
                return serve(api, args, profile, workspace, job, terminal, name, prefix, record)
            finally:
                if not record.exists():
                    record.with_suffix(".lock").unlink(missing_ok=True)
    except (ValueError, KeyError, TypeError, subprocess.CalledProcessError) as exc:
        if isinstance(exc, subprocess.CalledProcessError):
            raise api.BridgeError(f"workspace setup failed (exit {exc.returncode})") from None
        if isinstance(exc, (json.JSONDecodeError, KeyError, TypeError)):
            raise api.BridgeError("invalid workspace application or session record") from None
        raise api.BridgeError(str(exc)) from None
