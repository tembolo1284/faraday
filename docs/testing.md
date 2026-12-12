# Testing

[Home](../README.md)

## Execution contract

Run from the repository root on an isolated local stack.

Tests are sequential, own their containers and normally collect
logs and clean up on exit.

Do not run two tests against the same Compose project or fixed
bridge addresses.

Use `bash -n` and `shellcheck -x` before execution.

A successful test requires its assertions to pass, not merely
a running container.

## Functional and recovery suite

Run each script separately:

```bash
./scripts/smoke-test.sh
./scripts/recovery-test.sh
./scripts/resumption-test.sh
./scripts/book-test.sh
./scripts/tcp-recovery-test.sh
./scripts/tcp-recovery-book-test.sh
./scripts/tcp-recovery-failure-test.sh
./scripts/tcp-recovery-refusal-test.sh
./scripts/tcp-recovery-concurrent-test.sh
./scripts/tcp-recovery-udp-preferred-test.sh
./scripts/tcp-recovery-replay-test.sh
./scripts/tcp-recovery-concurrent-book-test.sh
```

| Script | Main acceptance criterion |
|---|---|
| smoke | Live convergence, no recovery, clean shutdown |
| recovery | Late-start UDP recovery, all historical events applied |
| resumption | UDP recovery followed by live publication |
| book | Independent nonempty live book comparison |
| tcp-recovery | Snapshot beyond UDP history and subsequent live trading |
| tcp-recovery-book | Nonempty snapshot matches independent expected book |
| tcp-recovery-failure | Unavailable endpoint fails closed; Planck continues trading |
| tcp-recovery-refusal | UDP refusal triggers TCP fallback |
| tcp-recovery-concurrent | Synchronization while workload remains active |
| tcp-recovery-udp-preferred | Recoverable gap uses UDP; zero TCP activity |
| tcp-recovery-replay | Missing post-snapshot event recovered via TCP replay |
| tcp-recovery-concurrent-book | Buffered post-snapshot event reconciled without replay |

All listed functional and recovery scripts have passed.

The last two scripts share a host Python harness using fixed
ports 39100/UDP and 39102/TCP.

They require:

- Direct Docker bridge access.
- One matching shard.
- Stream zero.
- At least two instruments.
- The tested price band configuration.

Run them separately. A transient address-in-use failure occurred
on immediate consecutive execution.

See [Operations](operations.md).

Book tests require images supporting `--book-export`.

## History boundaries

```bash
for profile in within near overflow large-gap; do
    HISTORY_PROFILE="$profile" ./scripts/history-test.sh || break
done
```

| Profile | Historical events | Expected outcome |
|---|---:|---|
| within | 31777 | Successful UDP recovery |
| near | 63454 | Successful UDP recovery |
| overflow | 79257 | History unavailable; fail closed |
| large-gap | 176125 | Gap exceeds recovery policy; fail closed |

All four profiles passed.

The expected Maxwell exit code is 1 for overflow and large-gap,
while the test itself passes.

Exact capacity equality has not been separately validated.

## Network impairment

```bash
for profile in light-loss moderate-loss heavy-loss duplication delay jitter reordering combined interruption; do
    FAULT_TEST_PROFILE="$profile" ./scripts/fault-test.sh || break
done
```

| Profile | Impairment |
|---|---|
| light-loss | 0.1% packet loss |
| moderate-loss | 1% packet loss |
| heavy-loss | 5% packet loss |
| duplication | 1% packet duplication |
| delay | 10 ms delay |
| jitter | 10 ms delay with 2 ms variation |
| reordering | Delay with configured reordering |
| combined | Delay, jitter, loss, duplication and reordering |
| interruption | 100% packet loss during impairment |

All nine profiles passed.

These tests use host privilege to configure netem in Planck's
network namespace.

They selectively impair outbound UDP to Maxwell, including
retransmissions and heartbeats.

Verify that Docker is local, the target namespace is correct,
and netem is available before running.

Do not run on a production host.

Baseline, impaired and resumed phases must converge, with
fault-specific assertions.

Reordering profile success does not independently prove that
packets actually reordered.

## Performance

```bash
TEST_ORDERS=1000000 \
TEST_SESSIONS=4 \
TEST_WINDOW=32 \
./scripts/load-test.sh
```

Additional workload scripts:

```bash
./scripts/stress-test.sh
./scripts/endurance-test.sh
./scripts/benchmark.sh
```

Stress defaults to 10 million timed orders.

Endurance defaults to 100 million timed orders.

Benchmark defaults to seven session/window combinations,
with three repetitions each.

See [Benchmarks](benchmarks.md).

## Independent book verification

The book workload establishes a deterministic expected state
using venue-assigned order identifiers.

Planck and Maxwell export their actual resting orders.

The verifier compares:

- Individual orders.
- Active instruments.
- Derived price levels.
- Aggregate depth.
- Best bid and offer.

The final replay and concurrent-book tests independently
compare six resting orders.

The verifier does not independently establish FIFO priority,
empty instrument registrations or the correctness of internal
price-level data structures.

## Evidence and coverage limits

Artifacts are grouped by test and UTC run ID.

Retain logs, resolved configuration, results, book exports
and verification output.

Raw consumed events may include duplicates. Compare unique
consumed events where appropriate.

A snapshot checkpoint can cover historical events without
incrementing the live consumption count.

Do not use one universal equality assertion across all
recovery modes.

The planned 12 recovery scenarios passed. This is not
exhaustive production qualification.

Further validation should cover:

- Multi-shard and multi-stream configurations.
- Exact history capacity boundaries.
- Persistent restart recovery.
- Longer time-based endurance runs.
- Independent FIFO verification.
- Downstream client recovery.
- Cross-instance AWS networking.

## Ferrumdesk execution and recovery tests

Run from the Faraday repository root with a local Docker daemon and the
pinned Planck and Maxwell images. The first three cases build the
Ferrumdesk test through Cargo. The TCP replay harness uses the executable
produced by `scripts/build-planck-live.sh` in the Ferrumdesk checkout.

```bash
desk="$HOME/rust-workspace/ferrumdesk"
client="$desk/target/faraday/planck-live-linux-amd64"

FARADAY_FERRUMDESK_DIR="$desk" ./scripts/book-test.sh
FARADAY_FERRUMDESK_DIR="$desk" FARADAY_BOOK_RECOVERY=udp ./scripts/book-test.sh
FARADAY_FERRUMDESK_DIR="$desk" FARADAY_BOOK_RECOVERY=tcp ./scripts/book-test.sh

FARADAY_PLANCK_LIVE_BIN="$client" ./scripts/tcp-recovery-replay-test.sh replay
FARADAY_PLANCK_LIVE_BIN="$client" FARADAY_REPLAY_FILL=1 \
    ./scripts/tcp-recovery-replay-test.sh replay
```

| Case | Expected result |
|---|---|
| Live partial fill | Two accepted orders, one trade, and a resting sell of six units at 10,004 |
| UDP catch-up | Maxwell requests and consumes both missed events. Final cursor is 3 and the live publication watermark is 0 |
| TCP snapshot fallback | UDP requests go unanswered. Maxwell installs one snapshot and reaches cursor 3 with zero individually consumed historical events |
| TCP replay with resting bid | One event is replayed. The original six-unit sell and the new non-crossing bid are both present |
| TCP replay with second fill | One event is replayed. The original sell has four units remaining. Ferrumdesk shows seller −6, buyer +6, and four booked fills after duplicate delivery |

For replay runs, inspect `harness.log`, `ferrumdesk.log`, `gate.json`,
`results.env`, and the three book CSVs in the printed artifacts directory.
Run the harnesses sequentially because the replay proxy uses fixed local ports.
These tests run locally without AWS resources.

## AWS execution orchestration regression tests

The AWS execution harness supports three execution modes:

| Mode | Recovery mechanism | Expected final book |
|---|---|---|
| live | Continuous UDP feed | Sell 6 at 10004 |
| late-start-udp | UDP retransmission | Sell 6 at 10004 |
| late-start-tcp | TCP snapshot fallback | Sell 6 at 10004 |

All modes use the same deterministic Ferrumdesk partial-fill
workload, pinned application images and independent book exports.

### Offline regression suite

Run from the Faraday repository root:

```bash
python3 -m py_compile \
    scripts/aws-execution-test.py \
    scripts/test-aws-execution.py

python3 scripts/test-aws-execution.py
```

The regression suite uses the Python standard library and a
simulated AWS runner. It does not require AWS credentials,
EC2 instances, Docker containers or network connectivity.

The suite covers:

- Default and explicit live execution.
- Late-start UDP recovery.
- Late-start TCP snapshot recovery.
- Service startup and shutdown ordering.
- Recovery endpoint configuration.
- Digest-pinned image validation.
- Recovery statistics and publication watermarks.
- Independent book comparison.
- Evidence file generation.
- Simulated remote command failures.
- Run-scoped container cleanup.
- Cleanup failure reporting.

The offline suite validates orchestration logic and the handling
of simulated responses. It does not establish that the generated
remote shell commands, actual application networking or recovery
protocols work correctly on EC2.

### Recovery invariants

| Statistic | Live | Late-start UDP | Late-start TCP |
|---|---:|---:|---:|
| Accepted orders | 2 | 2 | 2 |
| Executed trades | 1 | 1 | 1 |
| Resting orders | 1 | 1 | 1 |
| Published events | 2 | 2 | 2 |
| Maxwell consumed events | 2 | 2 | 0 |
| Next upstream sequence | 3 | 3 | 3 |
| Publication watermark | 2 | 0 | 0 |
| Maxwell UDP requests | 0 | Positive | Positive |
| Planck UDP requests | 0 | Positive | 0 |
| Planck retransmitted events | 0 | Positive | 0 |
| TCP snapshots | Disabled | Disabled | 1 |
| TCP replays | Disabled | Disabled | 0 |
| Snapshot resynchronizations | Not required | Not required | 1 |

The late-start UDP mode reconstructs the book by consuming
historical events without publishing them as new live events.

The late-start TCP mode reconstructs the book by installing
an authoritative snapshot. Consequently, the historical
events do not increment the individually consumed event count.

### AWS integration execution

Run these commands only after the development infrastructure
has been explicitly approved, provisioned and verified.

The image manifest must contain the digest-pinned ECR images
for Planck, Maxwell and the Ferrumdesk execution client.

The three application hosts must be running, reachable through
SSM and configured with the required application security
group rules.

The deployment identity must have the appropriate permissions
for the newly provisioned instance IDs.

From the Faraday repository root:

```bash
manifest=artifacts/aws-execution-images.json

for mode in live late-start-udp late-start-tcp; do
    run_id="$(date -u +%Y%m%dT%H%M%SZ)-${mode}"
    run_dir="artifacts/aws-execution/${run_id}"

    ./scripts/aws-execution-test.py \
        --profile faraday-deploy \
        --mode "$mode" \
        "$manifest" \
        "$run_dir" || break
done
```

Run scenarios sequentially because they use fixed application
container names and service ports.

The execution harness does not provision or destroy Terraform
resources. Infrastructure lifecycle management is a separate,
explicit operation.

### AWS evidence files

Each execution uses a new artifact directory.

| File | Purpose |
|---|---|
| expected.csv | Ferrumdesk expected resting orders |
| planck.csv | Planck authoritative resting orders |
| maxwell.csv | Maxwell reconstructed resting orders |
| planck.log | Final Planck log tail |
| maxwell.log | Final Maxwell log tail |
| recovery.json | Verified recovery counters for recovery modes |
| results.env | Successful execution summary |
| cleanup-errors.json | Cleanup failures, when present |
| Command-specific JSON | SSM command invocation results |

The successful execution summary is written only after the
execution checks and container cleanup complete successfully.

Recovery evidence alone does not indicate that the entire
execution passed. Inspect results.env and the process exit
status as well.

The log files contain bounded log tails rather than complete
container logs. Missing required statistics cause validation
to fail. SSM output truncation must be evaluated during the
AWS integration runs.

### AWS coverage status

The original live execution scenario has passed on three
private EC2 hosts.

The late-start UDP and TCP snapshot orchestration modes require
cross-instance AWS integration validation.

The gated TCP replay scenario is validated locally but is not
yet implemented in the AWS execution harness.

