#!/usr/bin/env bash
# Run only on a fresh isolated sibling source tree prepared by the pinned runner.
# See docs/managed-paper-wire-v5.md.
set -euo pipefail
umask 077
export GIT_NO_REPLACE_OBJECTS=1 RUSTUP_TOOLCHAIN=1.97.0 CARGO_NET_OFFLINE=true
[[ $# == 2 ]] || { echo 'usage: check_managed_v5.sh SOURCE_ROOT EVIDENCE_DIR' >&2; exit 2; }
root=$(realpath -e "$1")
out=$(realpath -e "$2")
cd "$root"
[[ -f "$out/pins" && ! -e "$out/report.json" && ! -e "$out/build.log" ]]
[[ $(rustc -V) == "rustc 1.97.0 "* && $(cargo -V) == "cargo 1.97.0 "* ]]
for name in dirac riskrt pauli planck ferrumquant faraday; do
    [[ -d "$name" && ! -L "$name" ]]
done
[[ ! -e target && ! -e venue ]]
export CARGO_TARGET_DIR="$root/target" CARGO_INCREMENTAL=0 CARGO_PROFILE_DEV_DEBUG=0
if [[ -z ${CXX:-} ]] && command -v g++-16 >/dev/null; then export CXX=g++-16; fi
if [[ -z ${CARGO_BUILD_JOBS:-} ]]; then export CARGO_BUILD_JOBS=4; fi
m=riskrt/integrations/planck/Cargo.toml
echo "Building the pinned wire-v5 paper consumers; log: $out/build.log"
trap 'rc=$?; tail -60 "$out/build.log" >&2; exit "$rc"' ERR
{
    rustc -Vv
    cargo -V
    "${CXX:-c++}" --version
    (cd dirac/fixtures/gate1 && sha256sum --strict --check SHA256SUMS)
    python3 -IB faraday/scripts/test-restart-v5.py
    for manifest in "$m" pauli/crates/pauli-planck/Cargo.toml; do
        cargo fmt --manifest-path "$manifest" -- --check
        opts=(--manifest-path "$manifest" --locked --offline --all-targets)
        cargo test "${opts[@]}"
        cargo clippy "${opts[@]}" -- -D warnings
    done
    cargo generate-lockfile --manifest-path planck/rust/planck-wire/Cargo.toml --offline
    cargo test --manifest-path planck/rust/planck-wire/Cargo.toml --locked --offline
    cargo build --manifest-path "$m" --locked --offline --example dirac_gate1 \
        --example managed_gate2 --example managed_gate3
    cmake -S planck -B venue -DCMAKE_BUILD_TYPE=Release -DPLANCK_NATIVE=OFF \
        -DPLANCK_BUILD_TESTS=OFF -DPLANCK_BUILD_CAPI=OFF -DPLANCK_BUILD_BENCH=OFF
    cmake --build venue --parallel 3 --target planckd planck-client planck-checkpoint \
        planck-state-audit planck-replay planck-standby
    for test in venue_identity checkpoint state_audit; do
        bash "planck/tests/e2e/${test}_smoke.sh" "$PWD/venue/apps"
    done
    python3 -IB planck/tests/e2e/managed_report_replay.py venue/apps
    python3 -IB planck/tests/e2e/client_following_smoke.py venue/apps
} >"$out/build.log" 2>&1
trap - ERR
mkdir "$out/gate2"
cp "$out/pins" "$out/gate2/pins"
python3 -IB faraday/scripts/paper_spot_recovery.py "$out/gate2" venue/apps target/debug/examples
python3 -IB faraday/scripts/managed_restart.py --wire-v5 "$out" venue/apps target/debug/examples
(
    cd "$out"
    sha256sum pins build.log gate2/{manifest,report}.json {manifest,report}.json > evidence.sha256
    sha256sum --strict --check evidence.sha256
)
echo "MANAGED WIRE V5 PAPER ACCEPTANCE PASSED; Gate 4 remains OPEN."
