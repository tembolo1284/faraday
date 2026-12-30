#!/usr/bin/env bash
# Build Planck's three tools at the wire v5 pin and run one drill on them.
# The packaged paper run and fixtures/gate4d.pins stay on wire v4.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
export GIT_NO_REPLACE_OBJECTS=1
stop() { echo "STOP - $*"; exit 1; }
case ${1:-twin} in
    twin) drill=gate4_v5.py ;;
    handoff) drill=gate4_v5_handoff.py ;;
    *) stop "usage: check_v5.sh [twin|handoff]" ;;
esac
git diff --quiet || stop "unstaged Faraday changes"
store="$HOME/faraday-evidence"
mkdir -p "$store"
mapfile -t rows < <(git show :fixtures/v5.pins)
pin=${rows[0]#planck }
[[ ${#rows[@]} == 1 && ${rows[0]} == "planck $pin" && $pin =~ ^[a-f0-9]{40}$ ]] \
    || stop "bad fixtures/v5.pins"
repo=${PLANCK_REPO:-$HOME/rust-workspace/planck}
[[ $(git -C "$repo" rev-parse --verify "$pin^{commit}" 2> /dev/null) == "$pin" ]] \
    || stop "Planck $pin is not in $repo"
if [[ -z ${CXX:-} ]] && command -v g++-16 > /dev/null; then export CXX=g++-16; fi
compiler=$("${CXX:-c++}" --version | head -n 1)
work=$(mktemp -d "$HOME/faraday-build.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
git -C "$repo" archive --prefix=planck/ "$pin" | tar xf - -C "$work"

echo "Building Planck $pin with $compiler"
{
    cmake -S "$work/planck" -B "$work/build" -DCMAKE_BUILD_TYPE=Release \
        -DPLANCK_NATIVE=OFF -DPLANCK_BUILD_TESTS=OFF -DPLANCK_BUILD_CAPI=OFF \
        -DPLANCK_BUILD_BENCH=OFF &&
    cmake --build "$work/build" --parallel 8 \
        --target planckd planck-state-audit planck-replay
} > "$work/build.log" 2>&1 || { tail -40 "$work/build.log"; stop "Planck build failed"; }
mkdir "$work/tools"
cp "$work/build/apps/"{planckd,planck-state-audit,planck-replay} "$work/tools/"

echo "Running the ${1:-twin} drill on wire v5"
python3 -IB "scripts/$drill" "$work/tools" "$store" "$(git write-tree)" "$pin" "$compiler"
