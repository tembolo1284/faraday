#!/usr/bin/env bash
set -euo pipefail
umask 077
export GIT_NO_REPLACE_OBJECTS=1
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
if (( $# > 1 )) || [[ ${1:-} != "" && $1 != --docker ]]; then
    echo "Usage: bash scripts/check_gate4a.sh [--docker]" >&2
    exit 2
fi
repo=${PLANCK_REPO:-$HOME/riskrt-gate3/planck}
pin=$(sed -n 's/^PLANCK_REVISION=//p' versions.env)
[[ $pin =~ ^[0-9a-f]{40}$ ]]
tree=$(git -C "$repo" rev-parse --verify "$pin^{tree}")
[[ $tree == 36ac505b2b6724689e55227fa58dcabb505292f4 ]] || {
    echo "Unexpected Planck source tree" >&2
    exit 1
}
mkdir -p artifacts/gate4
out=$(mktemp -d "$PWD/artifacts/gate4/local.XXXXXXXX")
echo "Local evidence: $out"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
git -C "$repo" archive --format=tar "$pin" | tar -xf - -C "$tmp"
for test in scripts/test-aws-*.py scripts/test-recovery-*.py; do
    echo "$test"
    python3 -B "$test" -q
done 2>&1 | tee "$out/tests.log"

cxx=${CXX:-g++}
if [[ -z ${CXX:-} ]] && command -v g++-16 >/dev/null; then cxx=g++-16; fi
echo "Building local Planck tools using $cxx"
bin="$tmp/bin"
mkdir "$bin"
(
    cd "$tmp"
    for src in src/*/*.cpp apps/{support,venue_identity,planckd,planck_client,planck_standby,planck_state_audit,planck_checkpoint,planck_replay}.cpp; do
        "$cxx" -std=c++2b -O2 -DNDEBUG -pthread -fno-exceptions -fno-rtti \
            -Iinclude -Iapps -c "$src" -o "$bin/${src//\//_}.o"
    done
    cd "$bin"
    for app in planckd planck-client planck-standby planck-state-audit planck-checkpoint planck-replay; do
        "$cxx" -pthread "apps_${app//-/_}.cpp.o" apps_{support,venue_identity}.cpp.o src_*.o -o "$app"
    done
)
{
    echo "Planck $pin tree $tree"
    echo "Faraday base $(git rev-parse HEAD)"
    "$cxx" --version
    sha256sum scripts/{gate4_restore.py,check_gate4a.sh} docker/planck-maintenance.Dockerfile versions.env
    (cd "$bin" && sha256sum planck*)
} > "$out/source.txt"
for t in venue_identity checkpoint state_audit; do
    bash "$tmp/tests/e2e/${t}_smoke.sh" "$bin"
done 2>&1 | tee "$out/smoke.log"

image=()
if [[ ${1:-} == --docker ]]; then
    docker build --platform linux/amd64 --iidfile "$out/image.id" \
        --label "org.opencontainers.image.revision=$pin" \
        -f docker/planck-maintenance.Dockerfile "$tmp"
    image=("$(cat "$out/image.id")")
    [[ ${image[0]} =~ ^sha256:[0-9a-f]{64}$ ]]
fi
python3 -IB scripts/gate4_restore.py "$tmp" "$bin" "$out" "${image[@]}"
