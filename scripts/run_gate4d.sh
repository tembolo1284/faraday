#!/usr/bin/env bash
set -euo pipefail
umask 077
out=$(realpath -m "${1:?supply a new output directory}")
cd "$(dirname "$0")"
sha256sum --quiet --strict -c checks.sha256
mkdir "$out"
mkdir "$out"/{dirac,gate2,gate3,feed}
for seq in 2 7; do
    f=day-sequence-$seq.json
    target/debug/examples/day_handoff export "$out/dirac/$f" "$seq"
    cmp "$out/dirac/$f" "dirac/fixtures/gate1/$f"
done
echo "Dirac reproduced both DAY proposals byte for byte"
cp pins "$out/gate2/"
cp pins "$out/gate3/"
cat pins checks.sha256 > "$out/feed/source.txt"
python3 -IB faraday/scripts/paper_spot_recovery.py "$out/gate2" build/apps target/debug/examples
python3 -IB faraday/scripts/managed_restart.py "$out/gate3" build/apps target/debug/examples
(cd faraday && python3 -IB scripts/gate4_feed.py ../build/apps ../target/debug/maxwell-server "$out/feed")
