"""Select just the public material and local routes for one configured application."""

import hashlib
import json
from pathlib import Path
import re
import subprocess
import os


def private_file(path, label):
    path = Path(path).expanduser()
    if (not path.is_file() or path.stat().st_uid != os.getuid() or path.stat().st_mode & 0o077
            or not path.stat().st_size or not os.access(path, os.R_OK)):
        raise ValueError(f"missing or insecure local {label}")
    return path


def guarded_environment(app):
    # Ask the normal local launcher to check its exit and run printenv in
    # place of the application. Only named non-secret settings are requested.
    keys = ["HTTPS_PROXY", "TZ", *app["guard_keys"]]
    if not all(re.fullmatch("[A-Z_][A-Z0-9_]*", key) for key in keys):
        raise ValueError("invalid guard setting name")
    result = subprocess.run(
        [Path(app["guard"]).expanduser(), *keys], stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, text=True, timeout=45, check=False,
        env={**os.environ, app["guard_executable_key"]: "/usr/bin/printenv"},
    )
    values = result.stdout.splitlines()
    if result.returncode or len(values) != len(keys):
        raise ValueError("the local launch guard did not approve this application")
    env = dict(zip(keys, values))
    if env.pop("HTTPS_PROXY") != app["upstream"]:
        raise ValueError("the checked route and the configured application route differ")
    location = subprocess.run(
        [Path(app["location"]).expanduser(), "env"],
        stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15, check=True,
    )
    names = {"TZ", "LANG", "LANGUAGE", "LC_ALL", "LC_TIME", "LC_MONETARY",
             "RG_LOCATION_NAME", "RG_LOCATION_TIMEZONE", "RG_LOCATION_LAT",
             "RG_LOCATION_LON", "RG_LOCATION_ACCURACY"}
    fields = dict(line.split("=", 1) for line in location.stdout.splitlines()
                  if line.partition("=")[0] in names and "=" in line)
    if fields.get("TZ") != env["TZ"] or fields.get("RG_LOCATION_NAME") != app["location_name"]:
        raise ValueError("the location profile changed")
    env.update(fields)
    return env


def account_source(source, entry, app):
    # Bind a prefix rule to the client selected by the pinned marker. Never
    # choose an account by iteration order or fall back to a second service.
    path = private_file(source["path"], "account file")
    keys = source.get("keys", [])
    if "key_prefix" in source:
        if (keys or source["key_prefix"] != app["issuer"] or source.get("subkeys") != ["key"]
                or "subcommand" in app):
            raise ValueError("unexpected local account selector")
        keys = [entry, "key"]
    elif keys != [entry, "key"] and not (keys == ["key"] and "subcommand" not in app):
        raise ValueError("the local account selector differs from the placeholder")
    # Only the selector goes into the local policy. No value or account
    # identifier from the login file enters a plan, check result or log.
    value = json.loads(path.read_bytes())
    for key in keys:
        value = value.get(key) if isinstance(value, dict) else None
    if not isinstance(value, str) or not value.strip():
        raise ValueError("missing local account entry for the requested service")
    return {"type": "json", "path": str(path), "keys": keys}


def application(api, args, profile, app):
    # Deliberately exclude the rest of the forwarding profile. In particular
    # it can include additional services, programs and user files.
    source = api.load_profile(args.profile, args.config)
    if source["remote"]["ssh_target"] != profile["remote"]["ssh_target"]:
        raise ValueError("the service and workspace hosts differ")
    if source["proxy"].get("enabled") is False:
        raise ValueError("the application service is disabled")
    cert = api.expand_path(source["proxy"]["ca_cert"])
    if not cert.is_absolute() or cert.name != "ca.cert.pem" or cert.is_symlink():
        raise ValueError("expected the local service's public certificate")
    ca = api.validate_public_ca(cert)
    private_file(cert.with_name("ca.key.pem"), "certificate key")
    config = private_file(app["broker_config"], "service configuration")
    broker = json.loads(config.read_text(encoding="utf-8"))
    if broker.get("upstream") != app["upstream"]:
        raise ValueError("the local proxy route changed")
    selected = [rule for rule in broker["rules"] if app["service"] in rule["hosts"]]
    if len(selected) != 1:
        raise ValueError("expected one matching local service")
    rule = selected[0]
    if (rule.get("strict_sentinel") is not True or rule.get("inject_if_missing") is not False
            or rule["token_source"]["type"] != "json" or not rule.get("require_sentinel")):
        raise ValueError("expected strict placeholder authentication")
    hosts = app["hosts"]
    if not isinstance(hosts, list) or app["service"] not in hosts or any(not any(
            host == pattern or (pattern.startswith("*.") and host.endswith(pattern[1:]))
            for pattern in rule["hosts"]) for host in hosts):
        raise ValueError("an application host falls outside the approved rule")
    items = [row for row in source["remote_files"]["files"] if row["path"] == app["placeholder"]]
    if len(items) != 1:
        raise ValueError("application placeholder missing")
    raw = items[0]["content"].encode()
    if hashlib.sha256(raw).hexdigest() != app["placeholder_sha256"]:
        raise ValueError("unrecognized placeholder file; refusing to stage it")
    markers = {key: value for key, value in json.loads(raw).items()
               if (key == app["issuer"] if "subcommand" in app else key.startswith(app["issuer"]))
               and value.get("key") == rule["require_sentinel"]}
    if len(markers) != 1:
        raise ValueError("the local service requires a matching placeholder")
    account = account_source(rule["token_source"], next(iter(markers)), app)
    domains = sorted({line.strip().lower() for line in
                      Path(app["domains"]).expanduser().read_text().splitlines()
                      if re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9.-]*\.[a-zA-Z][a-zA-Z0-9-]*", line.strip())})
    if not domains:
        raise ValueError("the local routing list is empty")
    local_policy = {
        "state_dir": str(cert.parent),
        "upstream": app["upstream"],
        "workspace": {"upstream": app["secondary"], "domains": domains, "pinned": app["pinned"]},
        "rules": [{**{k: rule[k] for k in ("header", "prefix", "strict_sentinel",
                                          "require_sentinel", "inject_if_missing")},
                   "token_source": account, "hosts": hosts}],
    }
    for route in (app["upstream"], app["secondary"]):
        endpoint = re.fullmatch(r"socks5h://127\.0\.0\.1:([1-9][0-9]{0,4})", route)
        if not endpoint or int(endpoint[1]) > 65535 or not api.tcp_listening(int(endpoint[1])):
            raise ValueError("a required local route is down")
    runtime = {key: app[key] for key in ("program", "options", "bind", "writable", "path")}
    history = app.get("history", {})
    if not isinstance(history, dict) or any(
            not re.fullmatch(r"[a-z][a-z0-9_-]{0,31}", name)
            or not isinstance(path, str) or not path.startswith("~/")
            or ".." in Path(path).parts or len(Path(path).parts) < 3
            for name, path in history.items()):
        raise ValueError("invalid application history directory")
    runtime["history"] = history
    runtime["env"] = {**app["environment"], **guarded_environment(app)}
    runtime["files"] = {app["marker_path"]: "placeholder", **app.get("files", {})}
    public = {"ca.pem": ca, "placeholder": json.dumps(markers).encode()}
    if app.get("location_file"):
        public["location"] = Path(app["location_file"]).expanduser().read_bytes()
        if len(public["location"]) > 128 or not re.fullmatch(rb"[-+.\d\s]+", public["location"]):
            raise ValueError("unexpected system location format")
        coords = public["location"].split()
        if len(coords) < 2:
            raise ValueError("incomplete system location")
        for key, value in zip(("RG_LOCATION_LAT", "RG_LOCATION_LON"), coords):
            if key in runtime["env"] and float(runtime["env"][key]) != float(value):
                raise ValueError("the system and application locations differ")
    return runtime, public, local_policy
