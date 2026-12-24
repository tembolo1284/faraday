#!/usr/bin/env bash
# pin ROOT FILE freezes committed inputs. run ROOT FILE never follows a branch.
set -euo pipefail
umask 077
export GIT_NO_REPLACE_OBJECTS=1 RUSTUP_TOOLCHAIN=1.97.0
[[ $# == 3 ]] || { echo "usage: $0 pin|run SIBLINGS PINS" >&2; exit 2; }
root=$(realpath -e "$2")
names=(dirac riskrt pauli planck faraday)
if [[ $1 == pin ]]; then
    rows=()
    for repo in "${names[@]}"; do
        tree=$(realpath -e "$root/$repo")
        [[ $(git -C "$tree" rev-parse --show-toplevel) == "$tree" ]]
        id=$(git -C "$tree" rev-parse --verify 'HEAD^{commit}')
        git -C "$tree" diff --exit-code --quiet "$id" -- || {
            echo "$repo has uncommitted changes" >&2
            exit 1
        }
        rows+=("$repo $id")
    done
    set -C
    printf '%s\n' "${rows[@]}" >"$3"
    exit 0
fi
[[ $1 == run ]] || exit 2
outdir="$root/faraday/artifacts/paper-spot"
mkdir -p "$outdir"
out=$(mktemp -d "$outdir/gate2-XXXXXXXX")
echo "Evidence in $out"
cp -- "$3" "$out/pins"
mapfile -t rows <"$out/pins"
[[ ${#rows[@]} == ${#names[@]} ]] || exit 2
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
for i in "${!names[@]}"; do
    repo=${names[i]}
    id=${rows[i]#* }
    [[ ${rows[i]} == "$repo $id" && $id =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || exit 2
    [[ $(git -C "$root/$repo" rev-parse --verify "$id^{commit}") == "$id" ]]
    mkdir "$work/$repo"
    git -C "$root/$repo" archive --format=tar "$id" | tar -xf - -C "$work/$repo"
done
cmp -- "$0" "$work/faraday/scripts/paper_spot_recovery.sh"
cd "$work"
[[ $(rustc -V) == "rustc 1.97.0 "* && $(cargo -V) == "cargo 1.97.0 "* ]]
export CARGO_TARGET_DIR="$work/target" CARGO_INCREMENTAL=0 CARGO_PROFILE_DEV_DEBUG=0
m=riskrt/integrations/planck/Cargo.toml
opts=(--locked --offline --manifest-path "$m")
{
    rustc -Vv
    cargo -V
    (cd dirac/fixtures/gate1 && sha256sum --check SHA256SUMS)
    cargo fmt --manifest-path "$m" -- --check
    cargo test "${opts[@]}" --all-targets
    cargo clippy "${opts[@]}" --all-targets -- -D warnings
    cargo build "${opts[@]}" --example managed_gate2 --example dirac_gate1
    cmake -S planck -B venue -DCMAKE_BUILD_TYPE=Release -DPLANCK_NATIVE=OFF \
        -DPLANCK_BUILD_TESTS=OFF -DPLANCK_BUILD_CAPI=OFF -DPLANCK_BUILD_BENCH=OFF
    cmake --build venue --parallel 3 --target planckd planck-state-audit
} >"$out/build.log" 2>&1
python3 -IB faraday/scripts/paper_spot_recovery.py "$out" venue/apps target/debug/examples
