mkdir -p docs

cat > docs/architecture.md <<'EOF'
# Architecture

[Home](../README.md)

## System boundary

Planck is authoritative for matching and resting orders. Maxwell maintains a derived view; it must not invent missing events or publish an invalid book as synchronized.

Faraday owns deployment configuration, version selection, workload orchestration and evidence collection, not matching or recovery business logic.

```mermaid
flowchart LR
    L[Load generator] -->|TCP 9000| P[Planck]
    P -->|UDP 9100| M[Maxwell]
    M -->|UDP 30000 requests| P
    M <-->|TCP 30002 snapshot and replay| P
    P --> A[Logs and book exports]
    M --> A
    A --> V[Faraday verification]
```

TCP recovery is optional and enabled by the recovery overlay. The base deployment uses UDP recovery only.

Planck sends unicast market data to Maxwell; retransmission responses return over UDP. TCP order entry is separate from recovery traffic.

## Local topology

| Service | Default address | Role |
|---|---|---|
| Planck | 172.28.0.10 | Matching, publication, recovery |
| Maxwell | 172.28.0.20 | Feed consumption and reconstruction |
| Loadgen | 172.28.0.30 | Ephemeral order-entry client |

All share the internal `trading` bridge (172.28.0.0/24). No host ports are published.

The tools profile enables loadgen; it is normally run as a disposable container. Host-side book tests require direct bridge reachability.

Containers drop capabilities, disallow privilege escalation and use bounded JSON log rotation. Automatic restarts are disabled deliberately.

## Data and lifecycle

Planck accepts orders, updates its authoritative state and emits sequenced market-data events.

Maxwell validates stream and sequence, applies events and tracks synchronization. Missing events trigger bounded recovery.

TCP recovery stages a candidate book, reconciles replay and buffered live events, and commits a consistent checkpoint. Recovery application is distinct from live downstream publication.

For clean live runs start Maxwell before Planck. For late-start tests deliberately start Planck first.

Stop Maxwell before Planck once the workload has converged; nonempty book tests keep the order-entry session alive until exports are complete. Planck disconnect cancellation can otherwise alter the intended comparison.

## Scope and limitations

The reference configuration is one shard, one feed stream and eight instruments.

Tests do not establish multi-shard recovery, restart epoch detection, durable failover or production downstream availability.

A Planck restart can reset sequence numbers; restart Maxwell with it.

See [Recovery](recovery.md) and [Deployment](deployment.md).
EOF
