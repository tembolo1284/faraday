# Managed BTC-USD paper acceptance

24 December 2026 · Rust 1.97.0 · integration design 0.5

## Gate 1 closed

Both native exports passed. Formatting, strict Clippy and all 66 pre-change
riskrt-planck tests passed. The suite includes wrong-account and wrong-run
refusals. External cases returned the following individual diagnostics.

| Case | Diagnostic |
| --- | --- |
| Altered economics | Handoff(InconsistentProposal) |
| Legacy v1 | UnsupportedInstruction |
| Missing file | ENOENT |
| Expired | ReplayExpired |
| Stale | StaleReplayInput |

## Gate 2 passed

Faraday run `gate2-UTOYSOfs` built the five frozen source trees. The 69
riskrt-planck tests, formatting and strict Clippy passed. A separate check
passed all 186 pauli-planck tests and strict Clippy.

| Opening USD | History | Before sequence 7 | Decision | Final free USD |
| --- | --- | --- | --- | --- |
| 10.00 | 3f877f88e493f9308190dd3517160fa6 | 6.40 | InsufficientUsd | 6.40 |
| 100.00 | f6e3b1a864dc431c8cbe93f8e8f8e74c | 96.40 | 9.09 held, 87.31 free, then NotSubmitted | 96.40 |

Each buyer held 9.09 USD initially and 5.49 USD after the 4,000-satoshi
fill. The venue confirmed cancellation of 6,000 lots. Each seller ended at
13.60 USD with zero BTC. Each stopped audit found five reports, one trade
and zero resting orders. Both ledgers conserved cash and inventory.

The restarted clients requested report 1. All five redelivered reports
matched. Reconciliation appended zero records and both receipt pairs were
byte-identical. Changed histories and changed receipts failed on isolated
copies without changing the original journal files. The funded release
survived reopening. No sequence 7 send claim or transmission occurred.

The report SHA-256 was
`320ed944b5ac4af8c29241444706f342765501e7353f50e0aceed578d25e1b75`.

This proves client recovery in one venue generation. Venue restart, verified
continuation and cross-epoch reconciliation remain Gate 3 work. The venue
was local. No live venue credentials or live orders were involved.

## Gate 3 passed for local managed BTC-USD paper recovery

The saved Faraday report SHA-256 is
`1a12049f3cb585c783bd7f57908670e06ff51615fd3145e7ca28fc1d8cb6b8d5`.
The six continuation proofs cover closed, open SIGTERM and open SIGKILL
for the two cash levels. Each final audit records one trade and no resting
orders. The funded runs rejected all seven invalid continuations. Sequence
7 was never sent. This records the saved run, independently of later pins.

## Gate 4 open

Keep wire v4 for the local rehearsal. Epoch changes alone grant no
continuation. Distributed identity policy must be settled before rollout.
Run `bash scripts/check_gate4a.sh` for the synthetic Planck restore check.
Use `--docker` to compare the maintenance image with native evidence.
Local runs under artifacts/gate4 do not certify AWS, feed recovery,
Ferrumlog, remote fencing or S3 recovery.
