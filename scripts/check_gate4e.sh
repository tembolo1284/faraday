#!/usr/bin/env bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
src=$(realpath -e "$1")
hash=${2:?expected Batch 08 evidence hash}
[[ $hash =~ ^[0-9a-f]{64}$ ]]
(
    cd "$src"
    echo "$hash  evidence.sha256" | sha256sum --strict -c -
    sha256sum --strict --quiet -c evidence.sha256
)
endpoint=${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}')}
[[ $endpoint == unix://* ]] || { echo "Local Docker socket required"; exit 1; }
unset DOCKER_CONTEXT BUILDX_BUILDER
export DOCKER_HOST=$endpoint
[[ $(docker version --format '{{.Server.Os}}/{{.Server.Arch}}') == linux/amd64 ]] ||
    { echo "Start the local Linux Docker engine with WSL integration"; exit 1; }
mkdir -p "$HOME/faraday-evidence"
if [[ -n ${FARADAY_STAGE_OUT:-} ]]; then
    out=$FARADAY_STAGE_OUT
    mkdir -- "$out"
else
    out=$(mktemp -d "$HOME/faraday-evidence/batch09.XXXXXXXX")
fi
echo "Evidence $out"
tmp=$(mktemp -d "$HOME/faraday-build.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
ctx="$tmp/context"
paper="$ctx/root/paper"
mkdir -p "$paper" "$out/docker" "$ctx/root"/{dev,proc,tmp,etc}
cp "$src/evidence.sha256" "$out/baseline.sha256"
echo "$hash  $out/baseline.sha256" | sha256sum -c -
cp "$src/paper.tar.gz" "$tmp/"
(cd "$tmp" && grep '  paper.tar.gz$' "$out/baseline.sha256" | sha256sum --strict -c -)
tar xzf "$tmp/paper.tar.gz" -C "$paper"
cmp "$src/pins" "$paper/pins"
cmp scripts/run_gate4d.sh "$paper/run-paper.sh"
cp "$paper/pins" "$out/"
git write-tree > "$out/faraday.tree"
echo "Running fresh native control"
env -i PATH=/usr/bin:/bin LC_ALL=C /bin/bash "$paper/run-paper.sh" "$out/native" 2>&1 | tee "$out/native.log"

if python3 -IB scripts/gate4e_compare.py "$src/run" "$out/native" "$out/native" > "$out/refusal.log" 2>&1; then
    echo "STOP - copied native result accepted"
    exit 1
fi
grep -Fq "docker reused evidence" "$out/refusal.log" || { cat "$out/refusal.log"; exit 1; }
echo "Copied native evidence rejected"

echo "Staging local runtime and building paper image"
env -i PATH=/usr/bin:/bin LC_ALL=C /usr/bin/python3 -IS scripts/gate4e_runtime.py "$ctx/root"
chmod -R a+rX "$ctx/root"
cp docker/gate4e.Dockerfile "$ctx/Dockerfile"
(cd "$ctx" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum) > "$out/runtime.sha256"
docker build --network=none --pull=false --iidfile "$out/image.id" "$ctx" 2>&1 | tee "$out/build.log"
image=$(cat "$out/image.id")
[[ $image =~ ^sha256:[0-9a-f]{64}$ ]]
echo "Running isolated image $image"
docker run --rm --pull=never --network none --read-only --cap-drop ALL \
    --security-opt no-new-privileges --pids-limit 256 --user 10001:10001 \
    --tmpfs /tmp:rw,nosuid,nodev,noexec,mode=1777,size=512m "$image" \
    > "$tmp/output.tar" 2> "$out/docker.log" || { cat "$out/docker.log"; exit 1; }
cat "$out/docker.log"
tar xf "$tmp/output.tar" --no-same-owner -C "$out/docker"
python3 -IB scripts/gate4e_compare.py "$src/run" "$out/native" "$out/docker/run" > "$out/report.json"
cd "$out"
sha256sum pins faraday.tree baseline.sha256 runtime.sha256 image.id *.log report.json \
    {native,docker/run}/{gate2,gate3,feed}/report.json \
    {native,docker/run}/{gate2,gate3}/manifest.json \
    {native,docker/run}/dirac/*.json {native,docker/run}/feed/source.txt > evidence.sha256
sha256sum --strict --quiet -c evidence.sha256
sha256sum evidence.sha256
echo "PASS Gate 4E local paper parity"
