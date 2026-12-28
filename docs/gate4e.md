# Gate 4E local BTC-USD paper parity

Run `bash scripts/check_gate4e.sh SOURCE HASH` on an x86-64 Ubuntu WSL
host with local Linux Docker. SOURCE is a Gate 4D evidence directory.
Use its previously recorded evidence.sha256 digest for HASH. Use only a
trusted package. An executable runtime is assembled from that package,
system Python, core utilities and their shared libraries.

The native and isolated runs reuse the same package and must match the
recorded proposals, manifests, economics, refusals and UDP recovery.
Wire v4 events exclude the last eight timestamp bytes in comparisons.
Venue histories must be fresh. The separate Maxwell trial uses loopback.
Docker writes temporary state in memory and exports evidence on exit.
Keep the evidence directory and image ID. Gate 4 stays open. This covers
process restart only. Host loss, remote fencing and AWS remain untested.
