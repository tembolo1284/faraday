# Gate 4F managed BTC-USD paper audit

Run `bash scripts/check_gate4f.sh DIR DIGEST BASE` with the original Gate 4E
evidence directory, its recorded evidence.sha256 digest and its Git commit.
Use the Gate 4C Ferrumlog archive and cached Rust 1.97.0 dependencies.
Set FERRUMLOG_ARCHIVE or supply FERRUMLOG_REPO for local reconstruction.

Only the six Docker restart trials enter a fresh local paper.audit topic.
The hash of each continuation binds the two Pauli report journals to the
settlement. For each history publish both accepts, the maker and taker
fills, then the buyer cancellation. This is deterministic audit order.
The key uses the history, client, order and report sequence. Count each
history and match ID once. Stop on disagreement or an uncertain append.

Kill the elected leader after records 3 and 28. Require both survivors
to agree before continuing and all three replicas to match on replay.
This is offline evidence publication on one host with one writer.
No submissions, ledger writes, AWS or live activity. Gate 4 remains open.
