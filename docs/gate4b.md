# Gate 4B local Maxwell recovery

Run `bash scripts/check_gate4b.sh` from Faraday. It uses the pinned Planck and
Maxwell trees. Override the source locations with PLANCK_REPO and MAXWELL_REPO.
Missing commits are fetched into temporary repositories. Cargo may fetch locked
dependencies. Evidence stays under `artifacts/gate4/feed.*/`.

The harness captures the BTC-USD feed before starting Maxwell. On each start
Maxwell must detect the gap and recover via UDP. Check the 6,000-lot bid,
its replay and deletion, and the stopped journal after SIGTERM and SIGKILL.
One copy of the first add from a different sender must be counted as foreign
after restart. The feed uses a fresh endpoint and receiver each generation.

This checks coordinated local recovery. Wire v4 cannot identify the venue
generation from a market-data packet. Same-address reuse, unattended recovery,
AWS deployment and live trading are outside this test.
