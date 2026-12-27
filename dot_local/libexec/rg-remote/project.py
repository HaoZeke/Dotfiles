"""Check a project's published revision before making its origin visible."""

import json
import os
import re
import subprocess
import tomllib


def needs_project(policy, argv, checking):
    if not policy:
        return False
    if not argv or argv[0] in ("-h", "--help", *policy["reads"]):
        return False
    if argv[0] != policy["action"]:
        raise ValueError("unsupported service action")
    if checking and len(argv) == 1:
        return True
    if argv[1:] in (["--help"], ["-h"]):
        return False
    # A project request starts with an explicit message and selection.
    # No saved conversation, local changes or implicit branch publication.
    options = {}
    rest = iter(argv[1:])
    for flag in rest:
        name, _, value = flag.partition("=")
        if name == "-m":
            name = "--message"
        if name not in ("--model", "--message", "--format") or name in options:
            raise ValueError("use only --message, --model and optional --format for a new request")
        if "=" not in flag:
            value = next(rest, "")
        if not value.strip() or value.startswith("-"):
            raise ValueError("missing service option value")
        options[name] = value
    if not {"--model", "--message"} <= options.keys() or options.get("--format", "text") not in ("text", "json"):
        raise ValueError("supply an explicit --model and a fresh --message")
    return True


def published_project(root, policy, private_file):
    trust = private_file(policy["trust_file"], "project trust file")
    decision = tomllib.loads(trust.read_text()).get("folders", {}).get(str(root), {})
    if decision.get("trusted") is not True or type(decision.get("decided_at")) is not int:
        raise ValueError("no existing trust decision for this checkout")
    # Only the existing decision for this exact path crosses the mount.
    # The original file and all other folder decisions stay on the laptop.
    folder = (f'[folders.{json.dumps(str(root), ensure_ascii=False)}]\n'
              f'trusted = {json.dumps(decision["trusted"])}\ndecided_at = {decision["decided_at"]}\n')
    meta = root / ".git"
    if not meta.is_dir() or not (meta / "config").is_file() or (meta / "config").is_symlink():
        raise ValueError("the project service requires a standalone checkout")
    if any((meta / name).is_symlink() for name in ("refs", "objects", "index", "HEAD", "packed-refs", "shallow")):
        raise ValueError("the project metadata must stay in the checkout")
    if any((meta / op).exists() for op in ("MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD",
                                           "rebase-merge", "rebase-apply", "sequencer", "BISECT_START")):
        raise ValueError("finish the current Git operation before sharing a project")

    def git(*args):
        result = subprocess.run(
            ["git", *args], cwd=root, stdin=subprocess.DEVNULL, capture_output=True, timeout=30,
            env={**os.environ, "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0",
                 "SSH_ASKPASS_REQUIRE": "never"},
        )
        if result.returncode:
            raise ValueError("cannot verify the project and its published branch")
        return result.stdout.decode("utf-8", errors="replace").rstrip("\n")

    if git("rev-parse", "--show-toplevel") != str(root):
        raise ValueError("the selected Git root changed")
    if git("status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=none"):
        raise ValueError("the project has staged, modified or untracked files")
    branch = git("symbolic-ref", "--short", "HEAD")
    tip = git("rev-parse", "--verify", "HEAD^{commit}")
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_./-]*", branch) or not re.fullmatch(
            r"(?:[a-f0-9]{40}|[a-f0-9]{64})", tip):
        raise ValueError("expected an unambiguous named branch and commit")
    remote = git("remote", "get-url", "--all", "origin")
    match = re.fullmatch(
        r"(?:(?:https://|ssh://git@)([a-zA-Z0-9.-]+)/|git@([a-zA-Z0-9.-]+):)"
        r"([a-zA-Z0-9_-][a-zA-Z0-9_.-]*(?:/[a-zA-Z0-9_-][a-zA-Z0-9_.-]*)+)", remote)
    if not match or (match[1] or match[2]) not in policy["origins"]:
        raise ValueError("expected a single approved origin without embedded credentials")
    url = f"https://{match[1] or match[2]}/{match[3]}"
    ref = "refs/heads/" + branch
    if git("ls-remote", "--exit-code", "--refs", "origin", ref) != tip + "\t" + ref:
        raise ValueError("the project tip differs from the published branch")
    # Provide a read-only replacement for the normally hidden configuration.
    # Never forward credential helpers, headers, include paths or push URLs.
    config = (f'[remote "origin"]\n\turl = {url}\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n'
              f'[branch "{branch}"]\n\tremote = origin\n\tmerge = {ref}\n')
    return {"project.config": config.encode(), "folder.toml": folder.encode(),
            "revision.json": json.dumps([ref, tip]).encode()}
