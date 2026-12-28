# Faraday

Faraday is the infrastructure and integration-testing repository for a small electronic trading platform. It builds pinned application revisions, runs the services on a private Docker network, and validates trading, market-data recovery and performance end to end.

| Component | Responsibility |
|---|---|
| [Planck](https://github.com/tembolo1284/planck) | C++23 matching engine, order entry, market-data publication and recovery service |
| [Maxwell](https://github.com/tembolo1284/maxwell) | Rust market-data ingestion, sequencing, recovery and order-book reconstruction |
| Faraday | Reproducible builds, orchestration, integration tests and operational tooling |

## Managed BTC-USD paper checks

Run `./faraday` for status, `./faraday pins` for revisions and
`./faraday inventory` for local evidence and worktrees.
See [the paper workflow](docs/integration_design.md) for verification and tests.

## Quick start

From the Faraday root, on a Linux host with Docker Engine and Compose v2-compatible CLI:

```bash
cp -n .env.example .env
./scripts/bootstrap.sh
./scripts/build.sh
./scripts/smoke-test.sh
```

See [Quick start](docs/quick_start.md) for prerequisites and manual operation.

## Current status

The local Docker/WSL deployment has passed the planned 12 recovery scenarios, 9 network fault profiles, 4 history profiles and a 21-run benchmark matrix. A 100-million-timed-order endurance run sustained approximately 128,469 orders/s with no reported sequence gaps or retransmissions. These results are workload- and environment-specific, not production guarantees. The final recovery tests independently compared six resting orders across the expected, Planck and Maxwell books.

## AWS setup

Faraday supports local Docker Compose and a Terraform-managed AWS dev deployment. The first AWS smoke test delivered all 5,327 Planck market-data events to Maxwell across two private EC2 hosts. The dev stack was torn down after validation. The S3 state backend remains available for the next deployment.

See [Deployment](docs/deployment.md) to join the existing AWS environment or bootstrap a separate account.

## Documentation

| Document | Contents |
|---|---|
| [Architecture](docs/architecture.md) | Components, network and ownership boundaries |
| [Quick start](docs/quick_start.md) | Build, launch, test and stop |
| [Configuration](docs/configuration.md) | Version pins, environment and limits |
| [Testing](docs/testing.md) | Test catalog and acceptance criteria |
| [Benchmarks](docs/benchmarks.md) | Measurements and interpretation |
| [Recovery](docs/recovery.md) | UDP, TCP snapshot and replay semantics |
| [Observability](docs/observability.md) | Logs, counters and artifacts |
| [Operations](docs/operations.md) | Troubleshooting and restart procedures |
| [Deployment](docs/deployment.md) | Local deployment, AWS onboarding and Terraform bootstrap |
| [Decisions](docs/decisions.md) | Design rationale and open work |

## Repository layout

`versions.env` pins applications; `.env.example` defines local defaults; `compose.yaml` runs the base stack; `compose.recovery.yaml` enables TCP fallback; `scripts/` contains builds, tests and shared helpers. `sources/` and `artifacts/` are generated locally and should not be committed.
