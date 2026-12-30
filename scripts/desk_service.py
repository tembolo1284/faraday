"""Checks for scripts/desk_service.sh: the composed services, and key material."""
import json, re, sys
from pathlib import Path


def composed(credentials, seconds, portfolio):
    """The three compose files together give exactly the reviewed services."""
    services = json.load(sys.stdin)["services"]
    assert sorted(services) == ["desk-exposure", "desk-observer"], sorted(services)
    for name, s in services.items():
        assert s["read_only"] is True and s["cap_drop"] == ["ALL"], name
        assert s["pull_policy"] == "never" and s["init"] is True, name
        assert s["restart"] == "on-failure:5", name
        assert s["security_opt"] == ["no-new-privileges:true"], name
        assert not {"environment", "env_file", "secrets", "ports", "privileged"} & set(s), name
        assert s["user"].split(":")[0] not in ("", "0", "root"), name
        assert s["command"][s["command"].index("--watch") + 1] == seconds, name
    mounts = {n: {v["target"]: v for v in s["volumes"]} for n, s in services.items()}
    watch, summary = mounts["desk-observer"], mounts["desk-exposure"]
    assert services["desk-observer"]["network_mode"] == "bridge"
    assert services["desk-exposure"]["network_mode"] == "none"
    assert services["desk-observer"]["command"][0] == "live"
    publish = ["publish", "/snapshot", "/policy/exposure-policy.json"]
    publish += ["--portfolio"] * (portfolio == "1") + ["--watch", seconds]
    assert services["desk-exposure"]["command"] == publish, "exposure command"
    assert sorted(watch) == ["/credentials/coinbase.env", "/snapshot"], sorted(watch)
    assert sorted(summary) == ["/policy/exposure-policy.json", "/snapshot"], sorted(summary)
    key = watch["/credentials/coinbase.env"]
    assert key["source"] == credentials and key["read_only"] is True
    assert all(v["source"] != credentials for v in summary.values())


def scan(credentials, *roots):
    """No long token of the key file appears under any of the given directories."""
    text = Path(credentials).read_text()
    secrets = {t.encode() for t in re.split(r"""[\s"'=]+|\\n""", text) if len(t) >= 24}
    if not secrets:
        sys.exit("key file format not recognised")
    for root in roots:
        for path in Path(root).rglob("*"):
            if path.is_file() and any(s in path.read_bytes() for s in secrets):
                sys.exit(f"key material found in {path}")


if __name__ == "__main__":
    if sys.argv[1] == "--scan":
        scan(*sys.argv[2:])
    else:
        composed(*sys.argv[1:])
