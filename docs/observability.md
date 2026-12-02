cat > docs/observability.md <<'EOF'
# Observability

[Home](../README.md)

## Objectives

Observability should establish whether the system is:

- Running.
- Processing orders.
- Publishing market data.
- Maintaining sequence integrity.
- Maintaining consistent order books.
- Recovering from transport failures.
- Operating within resource limits.

Monitoring should remain outside the application hot paths
where practical.

## Local signals

Planck emits engine, gateway, feed, latency and optional
TCP recovery counters.

Maxwell emits periodic status and a shutdown summary.

Inspect running services:

```bash
docker compose ps -a
docker compose logs --tail=50 planck maxwell
```

Follow logs:

```bash
docker compose logs -f planck maxwell
```

Inspect container resource usage:

```bash
docker stats --no-stream
```

Logs are rotated at 10 MB with three files per container.

Archive evidence before removing containers.

## Planck metrics

| Signal | Interpretation |
|---|---|
| Engine commands | Total processed engine commands |
| Accepted | Accepted new orders |
| Rejected | Rejected engine commands, including too-late cancels |
| Trades | Executed trades |
| Cancels | Successful cancellations |
| Resting | Current resting orders |
| Stalls | Engine stall counter |
| Gateway sessions | Active order-entry sessions |
| Gateway protocol errors | Protocol handling failures |
| Gateway unsent | Unsent gateway reports |
| Feed messages | Published upstream event count |
| Feed datagrams | Published datagram count |
| Feed heartbeats | Heartbeat activity |
| Feed send failures | Transport send errors |
| Retransmit requests | UDP recovery requests |
| Retransmitted | Events sent through UDP recovery |
| Refused | Unavailable or refused UDP recovery requests |

A rejected cancellation does not necessarily indicate
that a new order was rejected.

Feed send failures can accumulate while Maxwell is offline.

Compare counter deltas across workload phases before
attributing failures to live operation.

## TCP recovery metrics

| Signal | Interpretation |
|---|---|
| Connections | Recovery TCP connections |
| Snapshots | Snapshot requests |
| Made | Snapshots generated |
| Replays | Replay requests |
| Replayed | Events returned through TCP replay |
| Rejected | Rejected recovery operations |
| Protocol errors | Recovery protocol failures |
| Timeouts | Recovery operation timeouts |
| Overruns | Recovery capacity overruns |
| Streams lost | Recovery stream-loss counter |
| Tee dropped | Events dropped from recovery mirror |
| Messages | Events observed by recovery mirror |
| Bytes | Recovery response bytes |

Nonzero snapshot and replay counters are expected when
the corresponding recovery mechanisms are exercised.

They are not inherently errors.

Nonzero protocol errors, timeouts, overruns or dropped
mirror events require investigation.

## Maxwell metrics

| Signal | Interpretation |
|---|---|
| Next expected sequence | Next upstream event expected |
| Synchronized | Current sequence synchronization state |
| Consumed | Received and counted market-data events |
| Duplicates | Duplicate event observations |
| Buffered | Event buffering activity |
| Blocked | Blocked event activity |
| Rejected datagrams | Rejected input datagrams |
| Foreign datagrams | Input from an unexpected feed |
| Retransmission requests | UDP recovery requests |
| Resynchronizations | Completed synchronization transitions |
| Publication watermark | Downstream live publication progress |
| Instruments | Registered instruments |
| Resting orders | Current derived resting orders |
| Books consistent | Internal book consistency result |

A consistent internal book is not independently proven
equal to Planck's authoritative state.

Use the independent book verifier for that comparison.

Buffered counters may represent cumulative activity
rather than current buffer occupancy.

## Progress monitoring

Monitored load tests collect workload progress and
container resource samples independently.

For applicable live workloads:

```text
unique_consumed = raw_consumed - duplicates

observed_lag = published_events - unique_consumed
```

Asynchronous sampling can produce transient negative lag.

The formula must not be applied blindly after TCP
snapshot recovery.

A snapshot checkpoint may cover historical events
without increasing the live consumption count.

Use checkpoint-aware sequence comparisons instead.

## Artifact organization

Shared test helpers store evidence under:

```text
artifacts/<test>/<run-id>/
```

A run may contain:

| Artifact | Purpose |
|---|---|
| compose.resolved.yaml | Effective service configuration |
| planck.log | Planck application output |
| maxwell.log | Maxwell application output |
| loadgen.log | Load generator output |
| containers.txt | Container state |
| results.env | Machine-readable test results |
| benchmark.txt | Workload benchmark information |
| progress.csv | Periodic progress observations |
| resources.jsonl | Container resource observations |
| monitoring-errors.log | Monitoring failures and warnings |
| fault-stats.log | Network impairment statistics |
| harness.log | Controlled recovery harness output |
| expected.csv | Independently expected resting book |
| planck.csv | Authoritative resting-order export |
| maxwell.csv | Derived resting-order export |
| cleanup.log | Stack cleanup output |

Not every test produces every artifact.

Monitoring and verification evidence should be retained
alongside application revisions and effective configuration.

## Planned AWS observability

Cloud monitoring is future infrastructure.

The proposed design includes:

| Service | Responsibility |
|---|---|
| CloudWatch Logs | Centralized application logs |
| CloudWatch Metrics | Operational counters and resource metrics |
| CloudWatch Alarms | Health and threshold notifications |
| S3 | Durable benchmark and test artifacts |
| Systems Manager | Remote operational access |

Agents and log shipping should remain outside the
application hot paths.

## Proposed alert conditions

Future alerts should cover:

- Unexpected application exit.
- Sustained loss of synchronization.
- Required recovery failure.
- Growing sequence lag.
- Recovery mirror event loss.
- Repeated transport failures.
- Resource saturation.
- Missing operational telemetry.

Recovery activity by itself should not trigger an alarm.

Establish baselines and phase-aware thresholds before
enabling notifications.

No CloudWatch agents, dashboards, alarms or S3 artifact
pipelines have been deployed yet.
EOF
