#!/usr/bin/env bash
set -euo pipefail
umask 077

cd "$(dirname "$0")/.."

export GIT_NO_REPLACE_OBJECTS=1
export RUSTUP_TOOLCHAIN=1.97.0

[[ -z $(git status --porcelain) ]] || {
    echo "Dirty checkout"
    exit 1
}

pin=$(sed -n 's/^PLANCK_REVISION=//p' versions.env)

[[ $pin == 94cf821f6632282c1f361f66dcae0ab2da0d5c28 ]]

tree=36ac505b2b6724689e55227fa58dcabb505292f4
repo=

for p in \
    "${PLANCK_REPO:-}" \
    "$HOME/riskrt-gate3/planck" \
    "$HOME/cpp-workspace/planck" \
    "$HOME/rust-workspace/planck" \
    "$HOME/cpp-workspace/faraday/sources/planck"
do
    if [[ -d $p &&
          $(git -C "$p" rev-parse --verify "$pin^{tree}" 2>/dev/null) == "$tree" ]]
    then
        repo=$p
        break
    fi
done

[[ -n $repo ]] || {
    echo "Set PLANCK_REPO to the pinned checkout"
    exit 1
}

arc=${FERRUMLOG_ARCHIVE:-$HOME/ferrumlog-be5eac3ec358.tar.gz}

echo "f5d6c2a5cf0c4360bc8c2cb76e616911a8633513c2919e9f5f129ae6005cdae0  $arc" |
    sha256sum -c -

mkdir -p artifacts/gate4

out=$(mktemp -d "$PWD/artifacts/gate4/events.XXXXXXXX")

echo "Evidence: $out"

tmp=$(mktemp -d)

trap 'rm -rf -- "$tmp"' EXIT

mkdir "$tmp/planck"

git -C "$repo" archive "$pin" |
    tar xf - -C "$tmp/planck"

tar xzf "$arc" -C "$tmp"

export CARGO_TARGET_DIR="$tmp/target"
export CARGO_PROFILE_DEV_DEBUG=0

if [[ -z ${CXX:-} ]] && command -v g++-16 >/dev/null; then
    export CXX=g++-16
fi

echo "Building pinned Planck and Ferrumlog"

trap 'tail -40 "$out/build.log" >&2' ERR

{
    cmake \
        -S "$tmp/planck" \
        -B "$tmp/build" \
        -DCMAKE_BUILD_TYPE=Release \
        -DPLANCK_NATIVE=OFF \
        -DPLANCK_BUILD_TESTS=OFF \
        -DPLANCK_BUILD_CAPI=OFF \
        -DPLANCK_BUILD_BENCH=OFF

    cmake --build "$tmp/build" \
        --parallel 3 \
        --target \
        planckd \
        planck-client \
        planck-state-audit \
        planck-replay

    cargo build \
        --locked \
        --manifest-path "$tmp/ferrumlog/Cargo.toml" \
        -p fl-cli \
        -p fl-server \
        --bins

} > "$out/build.log" 2>&1

trap - ERR

{
    git rev-parse HEAD

    echo "planck $pin tree $tree"

    rustc -V
    cargo -V

    sha256sum \
        versions.env \
        scripts/{gate4c.py,gate4_events.py,check_gate4c2.sh,gate4_ready.py,test-gate4-ready.py}

    (
        cd "$tmp"

        sha256sum \
            ferrumlog/Cargo.lock \
            target/debug/{fl,fl-server} \
            build/apps/{planckd,planck-client,planck-state-audit,planck-replay}
    )

} > "$out/source.txt"

for i in 1 2; do
    mkdir "$out/round-$i"
    python3 -IB scripts/test-gate4-ready.py "$tmp" "$out/round-$i"
done
python3 -IB scripts/gate4_events.py "$tmp" "$out"
(cd "$out" && sha256sum {round-1/,round-2/,}{SIGTERM,SIGKILL}/prelogin.txt > readiness.sha256)

sha256sum "$out/report.json"
