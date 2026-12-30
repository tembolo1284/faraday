#!/usr/bin/env bash
# Supply the sibling workspace and a five-commit pin file from paper_spot_recovery.sh pin.
set -euo pipefail
umask 077
export GIT_NO_REPLACE_OBJECTS=1 RUSTUP_TOOLCHAIN=1.97.0
[[ $# == 2 || ( $# == 3 && $3 == --wire-v5 ) ]] || {
    echo 'usage: managed_restart.sh ROOT PINS [--wire-v5]' >&2; exit 2;
}
wire_v5=false
if [[ $# == 3 ]]; then wire_v5=true; fi
root=$(realpath -e "$1")
outdir="$root/faraday/artifacts/paper-spot"
mkdir -p "$outdir"
profile=gate3
if $wire_v5; then profile=wire-v5; fi
out=$(mktemp -d "$outdir/$profile-XXXXXXXX")
echo "Evidence in $out"
cp -- "$2" "$out/pins"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
names=(dirac riskrt pauli planck faraday)
if $wire_v5; then names=(dirac riskrt pauli planck faraday ferrumquant); fi
mapfile -t rows <"$out/pins"
[[ ${#rows[@]} == "${#names[@]}" ]]
for i in "${!names[@]}"; do
    repo=${names[i]}
    id=${rows[i]#* }
    [[ ${rows[i]} == "$repo $id" && $id =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]
    [[ $(git -C "$root/$repo" rev-parse --verify "$id^{commit}") == "$id" ]]
    mkdir "$work/$repo"
    git -C "$root/$repo" archive --format=tar "$id" | tar -xf - -C "$work/$repo"
done
cmp -- "$0" "$work/faraday/scripts/managed_restart.sh"
cd "$work"
if $wire_v5; then
    bash faraday/scripts/check_managed_v5.sh "$work" "$out"
    exit
fi
[[ $(rustc -V) == "rustc 1.97.0 "* && $(cargo -V) == "cargo 1.97.0 "* ]]
export CARGO_TARGET_DIR="$work/target" CARGO_INCREMENTAL=0 CARGO_PROFILE_DEV_DEBUG=0
m=riskrt/integrations/planck/Cargo.toml
{
    rustc -Vv
    cargo -V
    (cd dirac/fixtures/gate1 && sha256sum --check SHA256SUMS)
    for manifest in "$m" pauli/crates/pauli-planck/Cargo.toml; do
        cargo fmt --manifest-path "$manifest" -- --check
        opts=(--manifest-path "$manifest" --locked --offline --all-targets)
        cargo test "${opts[@]}"
        cargo clippy "${opts[@]}" -- -D warnings
    done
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
} >"$out/build.log" 2>&1
mkdir "$out/gate2"
cp "$out/pins" "$out/gate2/pins"
python3 -IB faraday/scripts/paper_spot_recovery.py "$out/gate2" venue/apps target/debug/examples
python3 -IB faraday/scripts/managed_restart.py "$out" venue/apps target/debug/examples
