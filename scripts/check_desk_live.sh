#!/usr/bin/env bash
# One live, view-only Coinbase read through the packaged desk watchers.
# Reuses the images of a verified fixture run. Prints counts, never balances.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
stop() { echo "STOP - $*"; exit 1; }
[[ $# == 2 && $1 =~ ^desk\.[A-Za-z0-9_-]+$ && $2 =~ ^[0-9a-f]{64}$ ]] \
    || stop "usage: check_desk_live.sh DESK_RUN SHA256"
store="$HOME/faraday-evidence"
base="$store/$1"
git diff --quiet || stop "unstaged Faraday changes"
./faraday verify "$1" "$2"
endpoint=${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}')}
[[ $endpoint == unix://* ]] || stop "local Docker socket required"
unset DOCKER_CONTEXT BUILDX_BUILDER
export DOCKER_HOST=$endpoint
[[ $(docker version --format '{{.Server.Os}}/{{.Server.Arch}}') == linux/amd64 ]] \
    || stop "start the local Linux Docker engine with WSL integration"

credentials=${DESK_CREDENTIALS:-$HOME/desk-credentials/coinbase-view.env}
policy=${DESK_POLICY:-$HOME/desk-snapshots/exposure-policy.json}
snapshot=${DESK_CONTAINER_SNAPSHOT:-$HOME/desk-snapshots/container-live}
products=${DESK_MARKS:-BTC-USD,ETH-USD,SOL-USD,ADA-USD,XRP-USD,LINK-USD}
marker="ferrumdesk-snapshot-v1 live"
[[ -f $credentials && ! -L $credentials ]] || stop "View-only key file not found at $credentials"
[[ $(stat -c '%a %u' "$credentials") =~ ^(400|600)\ $(id -u)$ ]] \
    || stop "the key file must be yours with permissions 400 or 600"
python3 -IB scripts/desk_credentials.py check "$credentials" > /dev/null \
    || stop "credentials file refused"
[[ -f $policy ]] || stop "limits file not found at $policy"
[[ $policy != "$snapshot"/* && $credentials != "$snapshot"/* ]] \
    || stop "the key and limits files must sit outside the snapshot directory"
[[ $products =~ ^[A-Z0-9]+-[A-Z0-9]+(,[A-Z0-9]+-[A-Z0-9]+)*$ ]] || stop "bad DESK_MARKS"
if [[ -e $snapshot ]]; then
    [[ -d $snapshot ]] || stop "$snapshot is not a directory"
    [[ -z $(ls -A "$snapshot") || $(cat "$snapshot/DESK_SNAPSHOT" 2> /dev/null) == "$marker" ]] \
        || stop "$snapshot is not a live snapshot directory"
else
    mkdir -p "$snapshot"
fi

out=$(mktemp -d "$store/desklive.XXXXXXXX")
echo "Evidence $out (counts only, no balances)"
cp "$base/pins" "$out/pins"
git write-tree > "$out/faraday.tree"
printf '%s %s\n' "$1" "$2" > "$out/source"
for name in desk-observer desk-exposure; do
    id=$(cat "$base/$name.image.id")
    [[ $(docker image inspect --format '{{.Id}}' "faraday-$name:dev" 2> /dev/null) == "$id" ]] \
        || stop "faraday-$name:dev is not the image verified in $1. Rerun scripts/check_desk.sh"
    echo "$id" > "$out/$name.image.id"
done

compose=(docker compose -f compose.desk.yaml -f compose.desk.live.yaml)
DESK_UID=$(id -u)
DESK_GID=$(id -g)
export DESK_UID DESK_GID DESK_SNAPSHOT="$snapshot" DESK_POLICY="$policy"
export DESK_CREDENTIALS="$credentials" DESK_MARKS="$products"
unset DESK_OBSERVER_IMAGE DESK_EXPOSURE_IMAGE COMPOSE_PROJECT_NAME DESK_WATCH_SECONDS
trap '"${compose[@]}" down --remove-orphans > /dev/null 2>&1 || true' EXIT
"${compose[@]}" config --format json > "$out/compose.json"
python3 -IB - "$out/compose.json" "$credentials" <<'PY' || stop "compose files not as reviewed"
import json, sys
services = json.load(open(sys.argv[1]))["services"]
assert sorted(services) == ["desk-exposure", "desk-observer"], sorted(services)
for name, s in services.items():
    assert s["read_only"] is True and s["cap_drop"] == ["ALL"], name
    assert s["pull_policy"] == "never", name
    assert s["security_opt"] == ["no-new-privileges:true"], name
    assert not {"environment", "env_file", "secrets", "ports", "privileged"} & set(s), name
    assert s["user"].split(":")[0] not in ("", "0", "root"), name
mounts = {n: {v["target"]: v for v in s["volumes"]} for n, s in services.items()}
watch, summary = mounts["desk-observer"], mounts["desk-exposure"]
assert services["desk-observer"]["network_mode"] == "bridge"
assert services["desk-exposure"]["network_mode"] == "none"
assert sorted(watch) == ["/credentials/coinbase.env", "/snapshot"], sorted(watch)
assert sorted(summary) == ["/policy/exposure-policy.json", "/snapshot"], sorted(summary)
key = watch["/credentials/coinbase.env"]
assert key["source"] == sys.argv[2] and key["read_only"] is True
assert all(v["source"] != sys.argv[2] for v in summary.values())
PY

run() { "${compose[@]}" run --rm -T "$@" < /dev/null; }
show() { grep -v '^ Container ' "$1" || true; }
started=$(date +%s)
echo "Reading Coinbase once with the View-only key"
run desk-observer live /credentials/coinbase.env /snapshot --marks "$products" \
    --history "$products" > "$out/observer.log" 2>&1 \
    || { show "$out/observer.log"; stop "live observation failed"; }
show "$out/observer.log"
echo "Publishing the exposure summary with no network"
run desk-exposure publish /snapshot /policy/exposure-policy.json > "$out/exposure.log" 2>&1 \
    || { show "$out/exposure.log"; stop "exposure summary failed"; }
show "$out/exposure.log"
{
    run desk-observer verify /snapshot/pauli/coinbase-accounts.json &&
    run desk-observer verify /snapshot/pauli/coinbase-marks.json &&
    run desk-observer verify /snapshot/pauli/coinbase-history.json &&
    run desk-exposure verify /snapshot/riskrt/crypto-exposure.json --counts-only
} > "$out/verify.log" 2>&1 || { show "$out/verify.log"; stop "verification failed"; }
show "$out/verify.log" | grep -v '^View-only display aid'

[[ $(cat "$snapshot/DESK_SNAPSHOT") == "$marker" ]] || stop "snapshot is not marked live"
for file in pauli/coinbase-accounts.json pauli/coinbase-marks.json \
    pauli/coinbase-history.json riskrt/crypto-exposure.json; do
    [[ -f $snapshot/$file && $(stat -c %Y "$snapshot/$file") -ge $started ]] \
        || stop "$file was not refreshed by this run"
done
[[ -z $(find "$snapshot" ! -user "$DESK_UID") ]] || stop "snapshot files are not yours"
[[ -z $(find "$snapshot/pauli" -type f ! -perm 600) ]] || stop "Pauli files must be private"
python3 -IB - "$credentials" "$out" "$snapshot" <<'PY' || stop "key material check failed"
import re, sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
secrets = {t.encode() for t in re.split(r"""[\s"'=]+|\\n""", text) if len(t) >= 24}
if not secrets:
    sys.exit("key file format not recognised")
for root in sys.argv[2:]:
    for path in Path(root).rglob("*"):
        if path.is_file() and any(s in path.read_bytes() for s in secrets):
            sys.exit(f"key material found in {path}")
PY
echo "No key material in the snapshot or the evidence"

cd "$out"
find . -type f ! -name evidence.sha256 -print0 | LC_ALL=C sort -z | xargs -0 sha256sum \
    > evidence.sha256
sha256sum --strict --quiet -c evidence.sha256
echo "PASS one live View-only read through the packaged watchers."
echo "Snapshot $snapshot"
digest=$(sha256sum < evidence.sha256 | cut -d' ' -f1)
echo "Recheck with ./faraday verify $(basename "$out") $digest"
