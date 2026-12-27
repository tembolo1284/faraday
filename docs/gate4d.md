# Local BTC-USD paper package

Run `bash scripts/check_gate4d.sh` from a clean Faraday checkout.
Use Rust 1.97.0 with cached dependencies and the sibling Rust repositories
under ~/rust-workspace. Supply PLANCK_REPO if needed. No branch is checked out.
The managed pins are independent of the existing Compose image defaults.

Keep Planck 94cf821 for the managed replay test missing at 67515b0.
Use wire v4 on loopback only. Require history, generation, epoch, catalog,
checkpoint and stopped audit continuity before settlement. Remote identity
and single-writer fencing remain open before distributed use.

The host-native archive contains only selected binaries, runners, fixtures,
pins and checksums. Verify evidence.sha256 before extracting paper.tar.gz
into an empty directory on the build host. From there run
`bash run-paper.sh /path/to/new-output-directory` to repeat without Git.
Dirac reproduces the two DAY files byte for byte before the managed
runners consume the pinned copies in Gates 2 and 3. Maxwell runs a
separate UDP recovery fixture on the same build. Ferrumlog is still a
separate Gate 4C rehearsal. No live venue, AWS or container parity claim.
Gate 4 remains open.
