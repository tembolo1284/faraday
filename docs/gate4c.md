# Gate 4C.1 — local paper audit recovery

Run `python3 -IB scripts/gate4c.py` in a clean Faraday checkout.
Set FERRUMLOG_ARCHIVE to the original pinned archive if outside HOME.
Use the same PLANCK_REPO as Gate 4A. Cargo builds the locked CLI and
server. Only the test node runs, on loopback with metrics disabled.

The node is down throughout the native Gate 4A run. Offset 0 identifies
the run, offsets 1 and 2 contain the two stopped-history audit records.
The publisher dies after the first audit is acknowledged. A fresh read
must match the expected prefix before the final record can be appended.
A replay must append nothing. On uncertainty stop and preserve artifacts.

This checks one writer and one node. It does not certify native producer
idempotence, a lost RPC response, per-fill logging, quorum failover or AWS.
Gate 4 remains open.
