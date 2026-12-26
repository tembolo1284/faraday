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

## Gate 4C.2 — individual paper reports

Run `bash scripts/check_gate4c2.sh` from a clean checkout. The script uses
the pinned Planck tree and the same Ferrumlog archive as 4C.1. Set
PLANCK_REPO or FERRUMLOG_ARCHIVE to override local paths.

Each stopped history yields two accepts, two execution reports and a
cancel. Publication order is a deterministic fixture order across clients.
The two executions represent one trade keyed by history and match ID.
A buyer report alone is incomplete. Kill the isolated node between sides
at counts 3 and 8. Verify the committed prefix before each append phase.
Compare the final ten records exactly and reconcile both trade pairs.
Negative tests use damaged copies. Evidence stays in artifacts/gate4/events.*.

This covers single-writer replay of retained reports after venue restart.
It makes no ledger postings. Live streaming, quorum failover and AWS remain open.
