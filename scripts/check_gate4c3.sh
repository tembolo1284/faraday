#!/usr/bin/env bash
set -euo pipefail
umask 077
export GIT_NO_REPLACE_OBJECTS=1 RUSTUP_TOOLCHAIN=1.97.0
src=$(realpath "${1:?Supply a Gate 4C.2 events directory}")
cd "$(dirname "$0")/.."
[[ -z $(git status --porcelain) ]] || { echo "Dirty checkout"; exit 1; }
prev=$(head -1 "$src/source.txt")
[[ $prev =~ ^[0-9a-f]{40}$ ]]
git merge-base --is-ancestor "$prev" HEAD
git diff --exit-code "$prev" HEAD -- versions.env scripts/{gate4c.py,gate4_events.py,check_gate4c2.sh,gate4_ready.py,test-gate4-ready.py}
arc=${FERRUMLOG_ARCHIVE:-$HOME/ferrumlog-be5eac3ec358.tar.gz}
echo "f5d6c2a5cf0c4360bc8c2cb76e616911a8633513c2919e9f5f129ae6005cdae0  $arc" | sha256sum -c -
mkdir -p artifacts/gate4
out=$(mktemp -d "$PWD/artifacts/gate4/raft.XXXXXXXX")
echo "Evidence: $out"
mkdir "$out/single"
cp "$src"/{source.txt,report.json,expected.tsv,committed.tsv} "$out/single/"
[[ $(head -1 "$out/single/source.txt") == "$prev" ]]
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
tar xzf "$arc" -C "$tmp"
export CARGO_TARGET_DIR="$tmp/target" CARGO_PROFILE_DEV_DEBUG=0
manifest="$tmp/ferrumlog/Cargo.toml"
echo "Building pinned Ferrumlog"
cargo build --locked --manifest-path "$manifest" -p fl-cli -p fl-server --bins \
    > "$out/build.log" 2>&1 || { tail -40 "$out/build.log"; exit 1; }
TMPDIR="$tmp" cargo test --locked --manifest-path "$manifest" -p fl-server \
    --test cluster -- --test-threads=1 2>&1 | tee "$out/cluster.txt"
grep -Fq 'test result: ok. 7 passed; 0 failed; 0 ignored;' "$out/cluster.txt"
{
    git rev-parse HEAD
    rustc -V
    cargo -V
    sha256sum versions.env scripts/{gate4c.py,check_gate4c3.sh,gate4_raft.py}
    (cd "$tmp" && sha256sum ferrumlog/Cargo.lock target/debug/{fl,fl-server})
} > "$out/source.txt"
python3 -IB scripts/gate4_raft.py "$tmp" "$out"
sha256sum "$out/report.json"

if [[ ${2:-} == --lost-reply ]]; then
    mkdir "$out/reply"

    TMPDIR="$tmp" cargo test --locked \
        --manifest-path "$tmp/ferrumlog/Cargo.toml" \
        -p fl-client \
        --test client \
        ambiguous_writes_are_retried_only_when_asked \
        -- --exact 2>&1 | tee "$out/reply/client-test.txt"

    grep -Fq 'test result: ok. 1 passed; 0 failed;' \
        "$out/reply/client-test.txt"

    python3 -IB scripts/gate4_reply.py "$tmp" "$out/reply"

    sha256sum "$out/reply/report.json"
fi

if [[ ${FARADAY_QUORUM:-0} == 1 ]]; then
    mkdir "$out/quorum"
    cargo test --locked --manifest-path "$tmp/ferrumlog/Cargo.toml" -p fl-raft --lib \
        2>&1 | tee "$out/quorum/core.txt"
    grep -Fq 'test result: ok. 32 passed; 0 failed;' "$out/quorum/core.txt"
    python3 -IB scripts/gate4_quorum.py "$tmp" "$out/quorum"
    sha256sum "$out/quorum/report.json"
fi
