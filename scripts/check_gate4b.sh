#!/usr/bin/env bash
set -euo pipefail
umask 077
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
export GIT_NO_REPLACE_OBJECTS=1 RUSTUP_TOOLCHAIN=1.97.0
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p artifacts/gate4
out=$(mktemp -d "$PWD/artifacts/gate4/feed.XXXXXXXX")
echo "Evidence and build log in $out"
echo "78f311fff7437b5a56cfd4c6e2486036293f1593725cc7a4fdb7f39e7bb652c5  fixtures/gate2-btc-usd.txt" | sha256sum -c -

extract() {
    local name=$1 tree=$2 pin repo
    shift 2
    pin=$(sed -n "s/^${name^^}_REVISION=//p" versions.env)
    [[ $pin =~ ^[a-f0-9]{40}$ ]] || { echo "Bad pin for $name"; exit 1; }
    for repo in "$@" "$PWD/sources/$name" "$HOME/cpp-workspace/faraday/sources/$name"; do
        if [[ -d $repo ]] && git -C "$repo" cat-file -e "$pin^{commit}" 2>/dev/null; then break; fi
        repo=
    done
    if [[ -z $repo ]]; then
        echo "Fetching pinned $name in a temporary repository"
        repo="$tmp/$name.git"
        git init -q --bare --object-format=sha1 "$repo"
        git -C "$repo" fetch --depth=1 --no-tags "https://github.com/tembolo1284/$name.git" "$pin"
    fi
    [[ $(git -C "$repo" rev-parse "$pin^{tree}") == "$tree" ]] ||
        { echo "Unexpected $name tree"; exit 1; }
    echo "$name $pin tree $tree" >> "$out/source.txt"
    mkdir "$tmp/$name"
    git -C "$repo" archive "$pin" | tar -xf - -C "$tmp/$name"
}
extract planck 36ac505b2b6724689e55227fa58dcabb505292f4 "${PLANCK_REPO:-$HOME/riskrt-gate3/planck}"
extract maxwell f7481e10fea7385e1de33673ea2d05c00e748f08 "${MAXWELL_REPO:-$HOME/rust-workspace/maxwell}" "$HOME/cpp-workspace/maxwell"
if [[ -z ${CXX:-} ]] && command -v g++-16 >/dev/null; then export CXX=g++-16; fi
export CARGO_TARGET_DIR="$tmp/target" CARGO_PROFILE_DEV_DEBUG=0
[[ $(rustc -V) == "rustc 1.97.0 "* && $(cargo -V) == "cargo 1.97.0 "* ]] ||
    { echo "Need Rust and Cargo 1.97.0"; exit 1; }
bin="$tmp/build/apps"
mx="$tmp/target/debug/maxwell-server"
echo "Building Planck and Maxwell"
{
    cmake -S "$tmp/planck" -B "$tmp/build" -DCMAKE_BUILD_TYPE=Release -DPLANCK_NATIVE=OFF \
        -DPLANCK_BUILD_TESTS=OFF -DPLANCK_BUILD_CAPI=OFF -DPLANCK_BUILD_BENCH=OFF
    cmake --build "$tmp/build" --parallel 3 --target planckd planck-client planck-checkpoint planck-state-audit
    (cd "$tmp/maxwell" && cargo build --locked -p maxwell-server --bin maxwell-server)
} > "$out/build.log" 2>&1
{
    git rev-parse HEAD
    rustc -V
    cargo -V
    sha256sum versions.env scripts/{check_gate4b.sh,gate4_feed.py} fixtures/gate2-btc-usd.txt
    (cd "$bin" && sha256sum planckd planck-client planck-checkpoint planck-state-audit)
    (cd "$(dirname "$mx")" && sha256sum maxwell-server)
} >> "$out/source.txt"
python3 -IB scripts/gate4_feed.py "$bin" "$mx" "$out"
sha256sum "$out/report.json"
