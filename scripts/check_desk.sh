#!/usr/bin/env bash
# Build the two view-only desk watchers from pinned sources, package each
# without a base image, and compare a container fixture run with native.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
export GIT_NO_REPLACE_OBJECTS=1 RUSTUP_TOOLCHAIN=1.97.0 CARGO_NET_OFFLINE=true
stop() { echo "STOP - $*"; exit 1; }
[[ $(rustc -V) == "rustc 1.97.0 "* && $(cargo -V) == "cargo 1.97.0 "* ]] \
    || stop "need Rust 1.97.0"
git diff --quiet || stop "unstaged Faraday changes"
endpoint=${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}')}
[[ $endpoint == unix://* ]] || stop "local Docker socket required"
unset DOCKER_CONTEXT BUILDX_BUILDER
export DOCKER_HOST=$endpoint
[[ $(docker version --format '{{.Server.Os}}/{{.Server.Arch}}') == linux/amd64 ]] \
    || stop "start the local Linux Docker engine with WSL integration"
compose=(docker compose -f compose.desk.yaml)
"${compose[@]}" version > /dev/null || stop "docker compose is required"

mkdir -p "$HOME/faraday-evidence"
out=$(mktemp -d "$HOME/faraday-evidence/desk.XXXXXXXX")
echo "Evidence $out"
work=$(mktemp -d "$HOME/faraday-build.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
git show :fixtures/desk.pins > "$out/pins"
git write-tree > "$out/faraday.tree"
mapfile -t rows < "$out/pins"
[[ ${#rows[@]} == 3 ]] || stop "expected three desk pins"
names=(pauli riskrt planck)
for i in 0 1 2; do
    name=${names[i]}
    rev=${rows[i]#* }
    [[ ${rows[i]} == "$name $rev" && $rev =~ ^[a-f0-9]{40}$ ]] || stop "bad pin for $name"
    repo="$HOME/rust-workspace/$name"
    only=.
    # Pauli's workspace names planck-wire by path. Nothing else of Planck is used.
    if [[ $name == planck ]]; then
        repo=${PLANCK_REPO:-$repo}
        only=rust/planck-wire
    fi
    [[ $(git -C "$repo" rev-parse --verify "$rev^{commit}" 2> /dev/null) == "$rev" ]] \
        || stop "$name $rev is not in $repo"
    git -C "$repo" archive --prefix="$name/" "$rev" -- "$only" | tar xf - -C "$work"
done

export CARGO_TARGET_DIR="$work/target" CARGO_INCREMENTAL=0
echo "Building pinned watchers. Build log $out/build.log"
{
    rustc -Vv &&
    cargo -V &&
    (cd "$work/pauli" &&
        cargo build --release --locked -p pauli-submit --example desk_observation) &&
    (cd "$work/riskrt" &&
        cargo build --release --locked --manifest-path integrations/pauli/Cargo.toml \
            --example desk_exposure)
} > "$out/build.log" 2>&1 || { tail -40 "$out/build.log"; stop "build failed"; }
observe="$work/target/release/examples/desk_observation"
expose="$work/target/release/examples/desk_exposure"
policy="$out/policy/exposure-policy.json"
mkdir -p "$out/policy" "$out/native" "$out/docker/snapshot"
cp "$work/riskrt/integrations/pauli/fixtures/desk/exposure-policy.json" "$policy"

echo "Running the native control"
# Containers start with umask 022, so the control does too.
native() { (umask 022 && env -i PATH=/usr/bin:/bin LC_ALL=C "$@"); }
{
    native "$observe" fixture "$out/native/snapshot" --marks --history &&
    native "$expose" publish "$out/native/snapshot" "$policy" &&
    native "$observe" verify "$out/native/snapshot/pauli/coinbase-accounts.json" &&
    native "$expose" verify "$out/native/snapshot/riskrt/crypto-exposure.json"
} > "$out/native.log" 2>&1 || { cat "$out/native.log"; stop "native control failed"; }

stage() {
    local ctx="$work/$1"
    mkdir -p "$ctx/root"/{dev,proc,tmp,etc,snapshot,policy,usr/local/bin}
    install -m 0555 "$2" "$ctx/root/usr/local/bin/desk"
    env -i PATH=/usr/bin:/bin LC_ALL=C /usr/bin/python3 -IS scripts/desk_runtime.py "$ctx/root"
    chmod -R a+rX "$ctx/root"
    cp docker/desk.Dockerfile "$ctx/Dockerfile"
    (cd "$ctx" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum) \
        > "$out/$1.runtime.sha256"
    docker build --network=none --pull=false --iidfile "$out/$1.image.id" \
        --tag "faraday-$1:dev" "$ctx" > "$out/$1.build.log" 2>&1 \
        || { cat "$out/$1.build.log"; stop "image build failed for $1"; }
    [[ $(cat "$out/$1.image.id") =~ ^sha256:[0-9a-f]{64}$ ]] || stop "no image id for $1"
    [[ $(docker image inspect --format '{{.Id}}' "faraday-$1:dev") \
        == $(cat "$out/$1.image.id") ]] || stop "tag faraday-$1:dev is not the new image"
    echo "Built faraday-$1:dev $(cat "$out/$1.image.id")"
}
echo "Staging runtimes and building images without a base image or network"
stage desk-observer "$observe"
stage desk-exposure "$expose"

DESK_UID=$(id -u)
DESK_GID=$(id -g)
export DESK_UID DESK_GID DESK_SNAPSHOT="$out/docker/snapshot" DESK_POLICY="$policy"
unset DESK_OBSERVER_IMAGE DESK_EXPOSURE_IMAGE COMPOSE_PROJECT_NAME
trap '"${compose[@]}" down --remove-orphans > /dev/null 2>&1 || true; rm -rf -- "$work"' EXIT
"${compose[@]}" config --format json > "$out/compose.json"
python3 -IB - "$out/compose.json" <<'PY' || stop "compose file is not isolated"
import json, sys
services = json.load(open(sys.argv[1]))["services"]
assert sorted(services) == ["desk-exposure", "desk-observer"], sorted(services)
for name, s in services.items():
    assert s["network_mode"] == "none" and s["read_only"] is True, name
    assert s["cap_drop"] == ["ALL"] and s["pull_policy"] == "never", name
    assert s["security_opt"] == ["no-new-privileges:true"], name
    assert not {"environment", "env_file", "secrets", "ports", "privileged"} & set(s), name
    assert s["user"].split(":")[0] not in ("", "0", "root"), name
PY
echo "Running the watchers in isolated containers"
run() { "${compose[@]}" run --rm -T "$@" < /dev/null; }
{
    run desk-observer &&
    run desk-exposure &&
    run desk-observer verify /snapshot/pauli/coinbase-accounts.json &&
    run desk-exposure verify /snapshot/riskrt/crypto-exposure.json
} > "$out/docker.log" 2>&1 || { cat "$out/docker.log"; stop "container run failed"; }
cat "$out/docker.log"

listing() { (cd "$1" && find . -printf '%m %y %p\n' | LC_ALL=C sort); }
diff -r "$out/native/snapshot" "$out/docker/snapshot" \
    || stop "container output differs from native"
diff <(listing "$out/native/snapshot") <(listing "$out/docker/snapshot") \
    || stop "container file modes differ from native"
[[ -z $(find "$out/docker/snapshot" ! -user "$DESK_UID") ]] \
    || stop "container files are not owned by the caller"
[[ $(cat "$out/docker/snapshot/DESK_SNAPSHOT") == "ferrumdesk-snapshot-v1 paper" ]] \
    || stop "snapshot is not marked paper"
if run desk-observer live /policy/absent.env /snapshot > "$out/refusal.log" 2>&1; then
    stop "the live action ran without credentials or network"
fi
diff -r "$out/native/snapshot" "$out/docker/snapshot" > /dev/null \
    || stop "the refused live action changed the snapshot"
echo "Live action refused: $(tail -1 "$out/refusal.log")"

cd "$out"
find . -type f ! -name evidence.sha256 -print0 | LC_ALL=C sort -z | xargs -0 sha256sum \
    > evidence.sha256
sha256sum --strict --quiet -c evidence.sha256
echo "PASS desk watchers match native in isolated containers. Paper fixture only."
digest=$(sha256sum < evidence.sha256 | cut -d' ' -f1)
echo "Recheck with ./faraday verify $(basename "$out") $digest"
