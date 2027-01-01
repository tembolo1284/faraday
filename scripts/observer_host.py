"""Turn the reviewed desk compose services into plain docker commands.

The observer host has Docker and no compose. What it runs is derived here from
the composed services, so nothing about a container is typed a second time.
A service property this file does not know stops the rendering.
"""
import json, re, shlex, sys
from pathlib import Path

KNOWN = {"cap_drop", "command", "entrypoint", "image", "init", "logging", "network_mode",
         "pull_policy", "read_only", "restart", "security_opt", "stop_grace_period",
         "stop_signal", "user", "volumes"}
MOUNT = {"type", "source", "target", "read_only"}


def arguments(service, container, image=None):
    """Everything after `docker run -d` or `docker create` for one composed service."""
    unknown = sorted(set(service) - KNOWN)
    assert not unknown, f"compose properties this renderer does not know: {unknown}"
    assert service["entrypoint"] is None and service["pull_policy"] == "never"
    assert service["read_only"] is True and service["init"] is True
    assert service["network_mode"] in ("none", "bridge"), service["network_mode"]
    grace = re.fullmatch(r"(\d+)s", service["stop_grace_period"])
    assert grace, service["stop_grace_period"]
    out = ["--name", container, "--pull", "never", "--user", service["user"]]
    out += ["--network", service["network_mode"], "--read-only", "--init"]
    out += ["--restart", service["restart"]]
    for capability in service["cap_drop"]:
        out += ["--cap-drop", capability]
    for option in service["security_opt"]:
        out += ["--security-opt", option]
    out += ["--stop-signal", service["stop_signal"], "--stop-timeout", grace.group(1)]
    out += ["--log-driver", service["logging"]["driver"]]
    for key, value in sorted(service["logging"]["options"].items()):
        out += ["--log-opt", f"{key}={value}"]
    for mount in service["volumes"]:
        assert mount["type"] == "bind" and set(mount) <= MOUNT, mount
        assert not re.search(r"[,\s]", mount["source"] + mount["target"]), mount
        out += ["--mount", f"type=bind,source={mount['source']},target={mount['target']}"
                + ",readonly" * bool(mount.get("read_only"))]
    out += [image or service["image"], *service["command"]]
    assert all(word and "\n" not in word for word in out), "empty or multi-line argument"
    return out


def host(services, root, owner, template):
    """The host script: the template with the containers of the composed services."""
    assert re.fullmatch(r"/[A-Za-z0-9._/-]+", root) and re.fullmatch(r"\d+:\d+", owner)
    sources = {"desk-observer": {f"{root}/snapshot", f"{root}/credentials/coinbase.env"},
               "desk-exposure": {f"{root}/snapshot", f"{root}/config/exposure-policy.json"}}
    values, watch = {"ROOT": root, "OWNER": owner}, set()
    for name, service in services.items():
        assert service["user"] == owner, service["user"]
        assert {mount["source"] for mount in service["volumes"]} == sources[name], name
        words = arguments(service, name, "IMAGE")
        image = len(words) - len(service["command"]) - 1
        assert words[image] == "IMAGE" and words[:image].count("IMAGE") == 0
        kind = name.removeprefix("desk-").upper()
        values[kind + "_OPTIONS"] = shlex.join(words[:image])
        values[kind + "_COMMAND"] = shlex.join(words[image + 1:])
        watch.add(service["command"][service["command"].index("--watch") + 1])
    (values["SECONDS"],) = watch
    text = Path(template).read_text()
    for key, value in values.items():
        assert text.count(f"@{key}@") == 1, key
        text = text.replace(f"@{key}@", value)
    assert not re.search(r"@[A-Z_]+@", text), "a value was not filled in"
    return text


def mounts(host):
    """Bind mounts of a container, whichever of the two ways they were asked for."""
    found = []
    for bind in host.get("Binds") or []:
        source, target, *mode = bind.split(":")
        found.append(("bind", source, target, "ro" not in ",".join(mode).split(",")))
    for mount in host.get("Mounts") or []:
        found.append((mount["Type"], mount["Source"], mount["Target"],
                      not mount.get("ReadOnly", False)))
    return sorted(found)


def view(inspected):
    """The properties of a created container that decide what it can do."""
    (container,) = inspected
    config, host = container["Config"], container["HostConfig"]
    seen = {
        "state": container["State"]["Status"],
        "image": container["Image"],
        "user": config["User"],
        "entrypoint": config["Entrypoint"],
        "command": config["Cmd"],
        "environment": sorted(config.get("Env") or []),
        "stop signal": config.get("StopSignal"),
        "stop timeout": config.get("StopTimeout"),
        "network": host["NetworkMode"],
        "read-only root": host["ReadonlyRootfs"],
        "init": host.get("Init"),
        "privileged": host["Privileged"],
        "capabilities added": host.get("CapAdd"),
        "capabilities dropped": host.get("CapDrop"),
        "security options": host.get("SecurityOpt"),
        "restart": host["RestartPolicy"],
        "logging": host["LogConfig"],
        "published ports": host.get("PortBindings"),
        "mounts": mounts(host),
    }
    return {key: value or None for key, value in seen.items()}


def compare(first, second):
    """Two created containers are the same in every property that matters."""
    ours, theirs = (view(json.load(open(path))) for path in (first, second))
    assert ours["state"] == "created" == theirs["state"], "a container was started"
    assert len(ours["mounts"] or []) == 2, ours["mounts"]
    differing = [key for key in ours if ours[key] != theirs[key]]
    for key in differing:
        print(f"  DIFFERENT {key}: plain docker {ours[key]!r}, compose {theirs[key]!r}")
    return len(ours), differing


if __name__ == "__main__":
    if len(sys.argv) in (4, 5) and sys.argv[1] == "render":
        services = json.load(sys.stdin)["services"]
        assert sorted(services) == ["desk-exposure", "desk-observer"], sorted(services)
        print("\n".join(arguments(services[sys.argv[2]], *sys.argv[3:])))
    elif len(sys.argv) == 5 and sys.argv[1] == "host":
        services = json.load(sys.stdin)["services"]
        assert sorted(services) == ["desk-exposure", "desk-observer"], sorted(services)
        sys.stdout.write(host(services, *sys.argv[2:]))
    elif len(sys.argv) == 4 and sys.argv[1] == "compare":
        count, differing = compare(*sys.argv[2:])
        if differing:
            sys.exit(1)
        print(f"  the same in all {count} properties compared")
    else:
        sys.exit("usage: observer_host.py render SERVICE CONTAINER [IMAGE] | compare A B"
                 " | host ROOT OWNER TEMPLATE")
