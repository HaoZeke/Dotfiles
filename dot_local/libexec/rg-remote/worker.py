"""Run a scheduled command in an isolated network with a live project mount."""

import json
import os
from pathlib import Path
import re
import select
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time


BASE = Path(__file__).resolve().parent
NETWORK = Path("/run/rg-web")


def copy_stream(reader, writer):
    while data := os.read(reader, 65536):
        view = memoryview(data)
        while view:
            view = view[os.write(writer, view):]


def relay(source, destination):
    """Relay both directions. The first EOF shuts down the sending half."""
    def send():
        try:
            copy_stream(source, destination.fileno())
        except OSError:
            pass
        try:
            destination.shutdown(socket.SHUT_WR)
        except OSError:
            pass

    thread = threading.Thread(target=send, daemon=True)
    thread.start()
    try:
        copy_stream(destination.fileno(), 1 if source == 0 else source)
    except OSError:
        pass


def filesystem_link():
    # SSHFS connects its transport over a socket pair. Its reconnect option
    # requests another stream when the sleeping laptop returns.
    # The helper can be reparented while the mount is still alive. Watch
    # the transport itself for closure, leaving its pending handshake intact.
    transport = select.poll()
    transport.register(0, 0)
    with socket.socket(socket.AF_UNIX) as connection:
        while True:
            try:
                connection.connect(str(BASE / "files.sock"))
                break
            except (FileNotFoundError, ConnectionRefusedError):
                if transport.poll(500):
                    return 1
        relay(0, connection)
    return 0


def web_stream(client):
    with client, socket.socket(socket.AF_UNIX) as upstream:
        try:
            upstream.connect(str(NETWORK / "proxy.sock"))
        except OSError:
            return
        relay(client.fileno(), upstream)
        try:
            client.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass


def web_listener(listener):
    while True:
        client, _ = listener.accept()
        threading.Thread(target=web_stream, args=(client,), daemon=True).start()


def child_status(code):
    return 128 - code if code < 0 else code


def run_application(command):
    # The checkout may have changed while the scheduler waited. Check what
    # the application will actually see before enabling the web connection.
    revision = NETWORK / "revision.json"
    if revision.is_file():
        ref, tip = json.loads(revision.read_text())
        # The working directory is the verified root. New objects and
        # FETCH_HEAD live only in the private metadata mount.
        info = Path(".git/objects/info")
        info.mkdir(parents=True)
        (info / "alternates").write_text("/run/rg-objects\n")
        # Some clients restore the index timestamp after checking for
        # changes. Preserve the staged state without allowing a write back.
        index = Path("/run/rg-index")
        if index.is_file():
            shutil.copyfile(index, ".git/index")
        os.environ["GIT_TERMINAL_PROMPT"] = "0"
        for args, expected in [
            (["symbolic-ref", "HEAD"], ref), (["rev-parse", "HEAD"], tip),
            (["status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=none"], ""),
        ]:
            check = subprocess.run(["git", *args], stdin=subprocess.DEVNULL,
                                   capture_output=True, timeout=60)
            if check.returncode or check.stdout.rstrip(b"\n") != expected.encode():
                raise RuntimeError("the mounted project differs from its checked revision")
    # This process lives inside the isolated network. Resolve names at the
    # other end of the forwarded socket. A missing socket closes the request.
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(32)
        threading.Thread(target=web_listener, args=(listener,), daemon=True).start()
        url = f"http://127.0.0.1:{listener.getsockname()[1]}"
        for name in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"):
            os.environ[name] = os.environ[name.lower()] = url
        os.environ["NO_PROXY"] = os.environ["no_proxy"] = "localhost,127.0.0.1,::1"
        # The foreground program receives terminal interrupts directly. Keep
        # its transport alive if it handles an interrupt without exiting.
        signal.signal(signal.SIGINT, lambda *_: None)
        return child_status(subprocess.call(command))


def mounted(path):
    # A stat on a FUSE path may block while the laptop is offline.
    with open("/proc/self/mountinfo", encoding="utf-8") as mounts:
        return any(line.split()[4] == str(path) for line in mounts)


def stop(proc):
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=4)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


def launch_mount(mount):
    transport = f"/usr/bin/python3 -I {BASE}/worker.py link"
    options = [
        "idmap=user", "reconnect", "auto_unmount", "nodev", "nosuid",
        "dir_cache=no", "attr_timeout=0", "entry_timeout=0", "negative_timeout=0",
        "sshfs_sync", "ssh_command=" + transport,
    ]
    client = subprocess.Popen(
        [BASE / "sshfs", "workspace:/", mount, "-f", "-o", ",".join(options)],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
    )
    try:
        deadline = time.monotonic() + 30
        while not mounted(mount):
            if client.poll() is not None or time.monotonic() > deadline:
                raise RuntimeError("cannot mount the laptop directory")
            time.sleep(0.05)
        return client
    except BaseException:
        stop(client)
        raise


def expand(path):
    return str(Path(path).expanduser())


def sandbox(settings, mount, command):
    home = str(Path.home())
    root = Path(settings["root"])
    cwd = Path(settings["cwd"])
    if not root.is_absolute() or not cwd.is_relative_to(root) or ".." in cwd.parts:
        raise RuntimeError("invalid project directory")
    env = {
        "HOME": home, "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8",
        "SHELL": "/bin/bash", "TERM": os.environ.get("TERM", "xterm-256color"),
        "USER": os.environ.get("USER", "user"), "GIT_OPTIONAL_LOCKS": "0",
        "TMPDIR": "/tmp",
    }
    for name in ("SLURM_JOB_ID", "SLURM_JOB_NAME", "SLURM_CPUS_PER_TASK", "SLURM_MEM_PER_NODE",
                 "COLORTERM", "LINES", "COLUMNS"):
        if name in os.environ:
            env[name] = os.environ[name]
    args = [
        "bwrap", "--unshare-all", "--unshare-user", "--disable-userns",
        "--die-with-parent", "--new-session", "--clearenv",
        "--ro-bind", "/usr", "/usr",
        "--symlink", "usr/lib", "/lib", "--symlink", "usr/lib", "/lib64",
        "--symlink", "usr/bin", "/bin", "--symlink", "usr/bin", "/sbin",
        "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp",
        "--dir", "/run", "--dir", home,
    ]
    for item in ("passwd", "group", "nsswitch.conf", "hosts", "ssl", "ca-certificates", "pki", "localtime"):
        path = "/etc/" + item
        if Path(path).exists():
            args += ["--ro-bind", path, path]
    args += ["--ro-bind" if settings["readonly"] else "--bind", str(mount / "work"), str(root)]
    app = settings.get("application")
    if app:
        # Bind the selected installation and policy files. The empty home
        # contains no remote login state, keys, user bus or other project.
        roots = Path("/etc/ssl/certs/ca-certificates.crt").read_bytes()
        public_ca = (BASE / "net/ca.pem").read_bytes()
        (BASE / "net/roots.pem").write_bytes(roots + b"\n" + public_ca)
        env["SSL_CERT_FILE"] = str(NETWORK / "roots.pem")
        env["CURL_CA_BUNDLE"] = env["SSL_CERT_FILE"]
        for name in app["bind"]:
            path = expand(name)
            args += ["--ro-bind", path, path]
        for path in app["writable"]:
            args += ["--dir", expand(path)]
        for name, path in app.get("history", {}).items():
            args += ["--bind", str(mount / ("history-" + name)), expand(path)]
        args += ["--ro-bind", str(BASE / "net"), str(NETWORK),
                 "--ro-bind", str(BASE / "worker.py"), "/run/worker.py"]
        if (BASE / "net/revision.json").is_file():
            if not settings["readonly"] or root != cwd:
                raise RuntimeError("a published project needs a read-only root")
            # A fetch needs scratch space even when the tip is up to date.
            # Attach only the source objects and immutable reference files.
            git = mount / "work/.git"
            args += ["--tmpfs", str(root / ".git"),
                     "--ro-bind", str(git / "objects"), "/run/rg-objects",
                     "--ro-bind-try", str(git / "index"), "/run/rg-index"]
            for item in ("HEAD", "refs", "packed-refs", "shallow"):
                flag = "--ro-bind" if item in ("HEAD", "refs") else "--ro-bind-try"
                args += [flag, str(git / item), str(root / ".git" / item)]
        for path, name in app["files"].items():
            args += ["--ro-bind", str(BASE / "net" / name), expand(path)]
        env.update({k: expand(v) if v.startswith("~/") else v for k, v in app["env"].items()})
        env["PATH"] = ":".join([*(expand(p) for p in app["path"]), "/usr/bin", "/bin"])
        command = ["/usr/bin/python3", "-I", "/run/worker.py", "app",
                   expand(app["program"]), *app["options"], *command[1:]]
    for name, value in env.items():
        args += ["--setenv", name, value]
    command = command or ["/bin/bash", "--noprofile", "--norc", "-i"]
    if os.isatty(0) and os.isatty(1):
        # The isolated session has no controlling terminal. Give it a new
        # one inside the namespace, with no transcript. Even the positional
        # form of script joins its arguments into shell input. Quote each.
        command = ["/usr/bin/script", "-q", "-e", "-O", "/dev/null", "-c",
                   "exec " + shlex.join(command)]
    return [*args, "--chdir", str(cwd), "--", *command]


def job(command):
    if not os.environ.get("SLURM_JOB_ID"):
        raise RuntimeError("a scheduled allocation is required")
    if not re.fullmatch(r"/run/user/[0-9]+/rg-live-[0-9a-f]{24}", str(BASE)):
        raise RuntimeError("invalid runtime directory")
    settings = json.loads((BASE / "settings.json").read_text(encoding="utf-8"))
    if settings["host"] != socket.gethostname() or settings["uid"] != str(os.getuid()):
        raise RuntimeError("scheduler host or account changed")
    mount = BASE / "mount"
    mount.mkdir(mode=0o700)
    args = sandbox(settings, mount, command)
    client = launch_mount(mount)
    try:
        with subprocess.Popen(args) as proc:
            try:
                return child_status(proc.wait())
            finally:
                stop(proc)
    finally:
        try:
            if mounted(mount):
                subprocess.run(["fusermount3", "-uz", mount], check=True, timeout=10)
        finally:
            stop(client)


def main():
    mode, *args = sys.argv[1:]
    if mode == "link":
        return filesystem_link()
    if mode == "app":
        return run_application(args)
    if mode != "job":
        return 2

    def interrupt(signum, _frame):
        raise SystemExit(128 + signum)

    for signum in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(signum, interrupt)
    return job(args)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
        print(f"remote workspace: {exc}", file=sys.stderr)
        sys.exit(1)
