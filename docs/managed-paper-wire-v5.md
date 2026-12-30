# Managed paper consumers on wire v5

The historical v4 package pins are unchanged. For a separate local v5 rehearsal,
supply a sibling workspace with six commit pins in this order: dirac, riskrt,
pauli, planck, faraday, ferrumquant. Each row is the repository name and exact
commit (Dirac uses SHA-256). Run
`bash faraday/scripts/managed_restart.sh ROOT PINS --wire-v5` from that
workspace. The runner archives the commits into a fresh directory, validates
and builds offline, and retains the evidence separately under
`artifacts/paper-spot/wire-v5-*`. No shared account or live venue is involved.

The wire-v5 profile requires the same economics, report prefix, restart
cancellation, and no-second-order conditions as the v4 drill. Both client-ID
files may extend only by the exact checksummed observation record. Keep
the original bytes, verify all other original ledger files are unchanged,
seal both ID snapshots and their extensions, and compare the reconstructed
floor before posting either terminal. Bad or rolled-back ID evidence must
refuse with no posting. Keep the original v4 acceptance historical.

This is the local managed v5 consumer exercise, not the distributed package,
Maxwell feed migration, remote ownership admission or Gate 4 closure.

This rehearsal uses one locally managed journal history without competing
writers. Generation and epoch are continuity observations, not remote
ownership authority. The separate lineage and handoff cases in
[integration_design.md](integration_design.md) remain distinct, including
Planck decision D-23.
