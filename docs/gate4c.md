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

## Gate 4C.3 — local Raft failover

Run `bash scripts/check_gate4c3.sh PATH_TO_EVENTS_DIRECTORY` with the
retained 4C.2 evidence and the same pinned Ferrumlog archive. Verify the
source and stream digests and require unchanged 4C.2 scripts and pins.
Run the seven cluster tests and replay the ten verified paper reports
through three loopback nodes with separate storage.
After reports 3 and 8, kill the elected leader between the buyer and
seller reports. Both survivors must agree on a new leader in a higher
term and serve the exact prefix before the writer appends the suffix.
Restart the old leader on its original data. Require all three local
reads to match and replay to leave the applied index unchanged.

Retain status tables, per-node streams, logs and the report under
artifacts/gate4/raft.*. Stop on ambiguous writes. This covers one
writer and acknowledged prefixes on one host. Lost acknowledgements,
multi-host fencing and AWS remain outside this drill. Gate 4 stays open.

Planck follow-up. A fresh 4C.2 run can observe the restart cancellation
after the client prints "caught up". The pinned test requires it in the
retained replay. Keep that test strict. This drill consumes a previously
verified stream and does not retest the venue restart.

## Gate 4C.4 — coordinate paper client login after restart

Run 4C.2 followed by 4C.3 using the new events directory. The original
Planck test and venue stay pinned. The listener can be ready before
the gateway retains the cancellation. For this isolated fixture, wait
for a complete stats sample with four rebuilt reports, one unsent report,
one disconnect cancellation, zero resting orders and no prior logins.
The counters guide login timing. The client must still replay the exact
6,000-lot cancellation as report 3 before catch-up. Check the stopped
journal in every run. A timeout fails the run without retrying it.

Two preliminary pairs and one publication pair exercise SIGTERM and
SIGKILL. Only the final ten reports enter Ferrumlog. Keep prior evidence
with its original checkout. This coordination applies to one synthetic
fixture. Uncoordinated startup and lost write replies remain open.

## Gate 4C.5 — lost produce replies

Run `bash scripts/check_gate4c3.sh EVENTS_DIRECTORY --lost-reply`.
After the usual cluster check, start a fresh three-node loopback cluster.
Withhold the reply for offset 3 and withhold the request for offset 8.
Each writer must time out after one try. Kill the leader and wait for
a higher term with a new committed entry before reading both survivors.

Only identical exact prefixes are eligible. Skip an observed record.
Append an absent record once. Stop on disagreement or any other prefix.
Require exact replay on all three nodes and an unchanged applied index.
Evidence stays under the Raft run's reply directory.

This relies on a single isolated writer, one unresolved request and a
confirmed new leader. A stale follower read alone cannot authorize retry.
The relay only handles the pinned local uncompressed unary fixture.
Gate 4 remains open. No multi-writer, remote or live guarantees.

## Gate 4C.6 — losing and restoring quorum

Run `FARADAY_QUORUM=1 bash scripts/check_gate4c3.sh EVENTS_DIRECTORY`.
The fresh three-node cluster uses the same ten retained paper reports.
At offsets 3 and 8, kill both followers. Require one unconfirmed proposal,
leader step-down, an extra log entry, unchanged commit and applied indexes,
and an unchanged visible stream.

At 3, restore one follower alongside the isolated node. At 8, stop the
isolated node and restore both followers first. Require a higher term,
a new committed entry and identical exact prefixes on the recovered pair.
The first pair must contain the record. The second must omit it.
Reconcile once and verify all three streams and a stable replay index.
Keep the quorum directory with the baseline run. This single-writer drill
covers process loss on one host. Gate 4 stays open.
