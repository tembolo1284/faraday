#!/usr/bin/env bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
export GIT_NO_REPLACE_OBJECTS=1 RUSTUP_TOOLCHAIN=1.97.0 CARGO_NET_OFFLINE=true
[[ -z $(git status --porcelain) ]] || { echo "Dirty Faraday checkout"; exit 1; }
[[ $(rustc -V) == "rustc 1.97.0 "* && $(cargo -V) == "cargo 1.97.0 "* ]]
mkdir -p artifacts/gate4
if [[ -n ${FARADAY_STAGE_OUT:-} ]]; then
    out=$FARADAY_STAGE_OUT
    mkdir -- "$out"
else
    out=$(mktemp -d "$PWD/artifacts/gate4/stack.XXXXXXXX")
fi
echo "Evidence $out"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
git show HEAD:fixtures/gate4d.pins > "$out/pins"
echo "faraday $(git rev-parse HEAD)" >> "$out/pins"
names=(dirac riskrt pauli planck maxwell faraday)
mapfile -t rows < "$out/pins"
[[ ${#rows[@]} == 6 ]]
for i in "${!names[@]}"; do
    name=${names[i]}
    rev=${rows[i]#* }
    [[ ${rows[i]} == "$name $rev" && $rev =~ ^([a-f0-9]{40}|[a-f0-9]{64})$ ]]
    repo="$HOME/rust-workspace/$name"
    if [[ $name == faraday ]]; then repo=$PWD; fi
    if [[ $name == planck ]]; then
        repo=
        for p in "${PLANCK_REPO:-}" "$HOME/.cache/faraday/planck-94cf821.git" "$HOME/riskrt-gate3/planck" "$HOME/cpp-workspace/planck" "$HOME/cpp-workspace/faraday/sources/planck"; do
            if [[ -d $p && $(git -C "$p" rev-parse --verify "$rev^{tree}" 2>/dev/null) == 36ac505b2b6724689e55227fa58dcabb505292f4 ]]; then
                repo=$p
                break
            fi
        done
        [[ -n $repo ]] || { echo "STOP - need Planck 94cf821 in PLANCK_REPO"; exit 1; }
    fi
    [[ $(git -C "$repo" rev-parse --verify "$rev^{commit}") == "$rev" ]]
    git -C "$repo" archive --prefix="$name/" "$rev" | tar xf - -C "$work"
done
cd "$work"
export CARGO_TARGET_DIR="$work/target" CARGO_PROFILE_DEV_DEBUG=0 CARGO_INCREMENTAL=0
if [[ -z ${CXX:-} ]] && command -v g++-16 >/dev/null; then export CXX=g++-16; fi
echo "Testing pinned paper sources. Build log $out/build.log"
exec 3>&2
trap 'tail -40 "$out/build.log" >&3' ERR
{
    rustc -Vv
    cargo -V
    bash dirac/scripts/check_gate1.sh
    echo "78f311fff7437b5a56cfd4c6e2486036293f1593725cc7a4fdb7f39e7bb652c5  faraday/fixtures/gate2-btc-usd.txt" | sha256sum -c -
    m=riskrt/integrations/planck/Cargo.toml
    for f in "$m" pauli/crates/pauli-planck/Cargo.toml; do
        cargo fmt --manifest-path "$f" -- --check
        cargo test --locked --manifest-path "$f" --all-targets
        cargo clippy --locked --manifest-path "$f" --all-targets -- -D warnings
    done
    cargo build --locked --manifest-path "$m" --example dirac_gate1 --example managed_gate2 --example managed_gate3
    (cd maxwell && cargo test --locked -p maxwell-planck -p maxwell-server --all-targets &&
        cargo build --locked -p maxwell-server --bin maxwell-server)
    cmake -S planck -B build -DCMAKE_BUILD_TYPE=Release -DPLANCK_NATIVE=OFF \
        -DPLANCK_BUILD_TESTS=OFF -DPLANCK_BUILD_CAPI=OFF -DPLANCK_BUILD_BENCH=OFF
    cmake --build build --parallel 3 --target planckd planck-client planck-state-audit \
        planck-checkpoint planck-replay planck-standby
    for t in venue_identity checkpoint state_audit; do
        bash "planck/tests/e2e/${t}_smoke.sh" "$PWD/build/apps"
    done
    mkdir "$out/readiness"
    python3 -IB faraday/scripts/test-gate4-ready.py "$work" "$out/readiness"
} > "$out/build.log" 2>&1
trap - ERR

mkdir package
cp "$out/pins" package/
cp faraday/scripts/run_gate4d.sh package/run-paper.sh
cp --parents build/apps/{planckd,planck-client,planck-state-audit,planck-checkpoint,planck-replay} \
    target/debug/{maxwell-server,examples/{day_handoff,dirac_gate1,managed_gate2,managed_gate3}} \
    dirac/fixtures/gate1/{SHA256SUMS,*.json} faraday/fixtures/gate2-btc-usd.txt \
    riskrt/integrations/planck/Cargo.lock riskrt/scripts/{planck_risk_lab,dirac_planck_risk_lab}.py \
    faraday/scripts/{paper_spot_recovery,managed_restart,restart_evidence,gate4_feed}.py package/
(cd package && find . -type f -print0 | sort -z | xargs -0 sha256sum > ../checks.sha256)
mv checks.sha256 package/
tar -C package -czf "$out/paper.tar.gz" .
mkdir unpacked
tar -C unpacked -xzf "$out/paper.tar.gz"
bash unpacked/run-paper.sh "$out/run"
cd "$out"
sha256sum paper.tar.gz pins build.log readiness/*/prelogin.txt run/dirac/*.json \
    run/{gate2,gate3,feed}/report.json run/{gate2,gate3}/manifest.json run/feed/source.txt > evidence.sha256
sha256sum --strict -c evidence.sha256
echo "PASS local Gate 4D package and separate feed trial"
