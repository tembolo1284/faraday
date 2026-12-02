cat > docs/recovery.md <<'EOF'
# Recovery

[Home](../README.md)

## Recovery objectives

Planck is the authoritative source of matching state.

Maxwell reconstructs a derived order book from sequenced
market-data events.

Recovery must preserve:

- Sequence integrity.
- Order-book consistency.
- Bounded resource usage.
- Explicit synchronization state.
- Predictable failure behavior.

Maxwell must not silently accept an unrecoverable gap.

## Recovery policy

```mermaid
flowchart TD
    A[Sequence gap or heartbeat watermark] --> B{UDP recovery possible?}
    B -->|Yes| C[Request missing UDP events]
    B -->|No or unavailable| D{TCP configured?}
    C -->|Success| E[Resume synchronized]
    C -->|Exhausted| D
    D -->|No| F[Fail closed]
    D -->|Yes| G[Stage snapshot]
    G --> H[Reconcile buffered live events and TCP replay]
    H -->|Consistent checkpoint| E
    G -->|Failure| F
    H -->|Failure| F
```

## UDP retransmission

Planck retains a bounded history of published events.

| Parameter | Reference value |
|---|---:|
| Planck UDP history capacity | 65536 events |
| Maxwell UDP gap policy | 100000 events |
| Default request batch | 128 events |

A gap within Maxwell's recovery policy can still exceed
Planck's actual retained history.

When the missing events are available, Maxwell requests
them through the UDP retransmission service.

Recovered events are applied in sequence.

Ordinary UDP recovery remains preferred even when TCP
fallback is enabled.

## TCP snapshot recovery

The TCP recovery overlay enables fallback when ordinary
UDP recovery is unavailable.

```bash
docker compose \
    -f compose.yaml \
    -f compose.recovery.yaml \
    config
```

Planck exposes its TCP recovery service on port 30002
by default.

Maxwell requests a snapshot containing resting orders
and an upstream sequence checkpoint.

The snapshot is translated and validated before replacing
the active derived state.

The candidate book is staged separately from the active
book.

Snapshot installation therefore requires additional
temporary memory.

## Concurrent recovery

Planck may continue processing orders while Maxwell
is recovering.

Events generated after the snapshot checkpoint may
arrive through the live UDP feed.

Maxwell buffers and reconciles these events against
the staged snapshot.

A snapshot is not sufficient by itself if later events
are missing.

## TCP replay

When the snapshot and buffered live events cannot cover
the observed upstream watermark, Maxwell requests the
missing sequence range through TCP replay.

The recovery coordinator reconciles replayed and buffered
events before committing a consistent checkpoint.

The controlled integration harness validates two cases:

1. A post-snapshot UDP event is deliberately dropped.
   Maxwell must retrieve it through TCP replay.

2. The same type of event is delivered while recovery
   is active. Maxwell must reconcile the buffered event
   without unnecessary replay.

Both cases independently verify the final resting book.

## Sequence and publication semantics

The next upstream sequence is the next event expected,
not the number of events published downstream.

A snapshot at sequence N can establish the next expected
sequence N+1 without consuming N individual events.

Recovery events reconstruct state but are not republished
as ordinary live events.

The downstream publication watermark is separate from
the upstream sequence cursor.

A zero publication watermark is valid after snapshot-only
or recovery-only reconstruction.

### Example

Suppose Planck has published 176115 events.

Maxwell receives a snapshot at sequence 176114 and
recovers one additional event.

The final upstream cursor becomes 176116.

The downstream publication watermark can remain zero
because the recovered event was applied to reconstruct
state rather than published as a new live event.

## Validated recovery examples

| Scenario | Observed evidence |
|---|---|
| UDP preferred | 37098 recovered events, 324 requests, zero TCP connections |
| UDP refusal | 79255 historical events, 3 UDP refusals, 1 TCP snapshot |
| TCP unavailable | Maxwell exit 1; Planck continued trading |
| Concurrent recovery | 200000 accepted, 352616 published, cursor 352617 |
| Nonempty snapshot | Five resting orders independently matched |
| Forced replay | Snapshot 176114, one replayed event, cursor 176116 |
| Concurrent book | Snapshot 176119, no replay, cursor 176121 |

### Final independent book tests

| Metric | Forced replay | Concurrent book |
|---|---:|---:|
| Accepted orders | 100010 | 100010 |
| Published events | 176115 | 176120 |
| Snapshot checkpoint | 176114 | 176119 |
| TCP snapshots | 1 | 1 |
| TCP replay requests | 1 | 0 |
| TCP replayed events | 1 | 0 |
| UDP retransmission requests | 0 | 0 |
| Final upstream cursor | 176116 | 176121 |
| Final resting orders | 6 | 6 |
| Resynchronizations | 1 | 1 |
| Book differences | 0 | 0 |

Artifact locations:

```text
artifacts/tcp-recovery-replay/20261202T014718Z-611320/
artifacts/tcp-recovery-concurrent-book/20261202T015006Z-616370/
```

Both tests verify:

- Expected book versus Planck.
- Expected book versus Maxwell.
- Planck versus Maxwell.

The comparisons cover individual orders, active instruments,
derived price levels, depth and best bid/offer.

## Failure behavior

Recovery is bounded by:

- Retained event history.
- Snapshot capacity.
- Replay capacity.
- Live-event buffering.
- Request and recovery deadlines.

A failed required recovery stops Maxwell rather than
silently accepting a gap.

The unavailable-endpoint integration test verifies that
Planck can continue accepting orders after Maxwell fails.

This establishes isolation for the tested recovery failure,
not every possible failure mode.

## Restart semantics

TCP snapshot recovery is not durable disaster recovery.

A Planck restart may reset upstream sequence numbers.

Persistent restart recovery and epoch detection are
not established.

Restart Planck and Maxwell together for a clean session.

## Remaining limitations

Snapshot FIFO ordering is reconstructed, but independent
CSV checks do not verify FIFO priority.

Multi-stream and multi-shard recovery require additional
validation.

Downstream client continuity across recovery is not yet
independently established.

See [Testing](testing.md) for the complete integration
test catalog.
EOF
