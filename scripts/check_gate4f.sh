#!/usr/bin/env bash
set -euo pipefail
umask 077
export GIT_NO_REPLACE_OBJECTS=1 RUSTUP_TOOLCHAIN=1.97.0 CARGO_NET_OFFLINE=true
GATE4E=$(realpath -e "$1")
export GATE4E
hash=$2
base=$3
cd "$(dirname "$0")/.."
[[ $hash =~ ^[0-9a-f]{64}$ && $base =~ ^[0-9a-f]{40}$ ]]
git merge-base --is-ancestor "$base" HEAD
tree=$(git rev-parse "$base^{tree}")
verify() (
    cd "$GATE4E"
    echo "$hash  evidence.sha256" | sha256sum --strict -c -
    sha256sum --strict --quiet -c evidence.sha256
    grep -Fxq "$tree" faraday.tree || { echo "Wrong Batch 09 tree"; exit 1; }
)
verify
mkdir -p "$HOME/faraday-evidence"
if [[ -n ${FARADAY_STAGE_OUT:-} ]]; then
    out=$FARADAY_STAGE_OUT
    mkdir -- "$out"
else
    out=$(mktemp -d "$HOME/faraday-evidence/batch10.XXXXXXXX")
fi
echo "Evidence $out"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
pin=be5eac3ec3588d94767be7301e5d8ae32e8d5a2f
arc=${FERRUMLOG_ARCHIVE:-$HOME/ferrumlog-be5eac3ec358.tar.gz}
if [[ -f $arc ]]; then
    cp "$arc" "$tmp/fl.tar.gz"
else
    git -C "${FERRUMLOG_REPO:-$HOME/rust-workspace/ferrumlog}" archive \
        --prefix=ferrumlog/ "$pin" | gzip -n > "$tmp/fl.tar.gz"
fi
echo "f5d6c2a5cf0c4360bc8c2cb76e616911a8633513c2919e9f5f129ae6005cdae0  $tmp/fl.tar.gz" | sha256sum -c -
tar xzf "$tmp/fl.tar.gz" -C "$tmp"
export CARGO_PROFILE_DEV_DEBUG=0 CARGO_TARGET_DIR="$tmp/target"
manifest="$tmp/ferrumlog/Cargo.toml"
echo "Building pinned Ferrumlog offline"
cargo build --locked --manifest-path "$manifest" -p fl-cli -p fl-server --bins \
    > "$out/build.log" 2>&1 || { tail -35 "$out/build.log"; exit 1; }
TMPDIR="$tmp" cargo test --locked --manifest-path "$manifest" -p fl-server \
    --test cluster -- --test-threads=1 2>&1 | tee "$out/cluster.log"
grep -Fq 'test result: ok. 7 passed; 0 failed; 0 ignored;' "$out/cluster.log"
git write-tree > "$out/faraday.tree"
cp "$GATE4E/evidence.sha256" "$out/baseline.sha256"
{
    echo "gate4e $base"
    echo "ferrumlog $pin"
    rustc -V
    sha256sum scripts/{check_gate4f.sh,gate4f.py,gate4c.py,gate4_raft.py}
    (cd "$tmp" && sha256sum fl.tar.gz ferrumlog/Cargo.lock target/debug/{fl,fl-server})
} > "$out/source.txt"
python3 -IB scripts/gate4f.py "$tmp" "$out"
verify
cd "$out"
for n in 1 2 3; do cmp expected.tsv "replay-$n.tsv"; done
sha256sum faraday.tree baseline.sha256 source.txt *.tsv *.status *.log report.json > evidence.sha256
sha256sum --strict --quiet -c evidence.sha256
sha256sum evidence.sha256
echo "PASS Gate 4F. 30 reports, 6 trades, 2 leader losses, 3 replicas, 0 replay appends."
