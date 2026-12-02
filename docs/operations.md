# Operations

[Home](../README.md)

## Operational principles

Planck is the authoritative matching engine.

Maxwell maintains derived market state and must not silently
continue with an invalid or incomplete book.

Faraday coordinates application lifecycle, configuration,
testing and evidence collection.

Operational procedures should preserve:

- Sequence integrity.
- Explicit synchronization state.
- Predictable application lifecycle.
- Reproducible configuration.
- Diagnostic evidence.

## Preflight checks

Before starting a deployment:

```bash
docker info
docker compose version
docker compose config --quiet
docker compose ps -a
```

Confirm that:

- Required images are available locally.
- Application revisions match the intended deployment.
- The configured subnet does not conflict with another network.
- No previous test owns the Compose project.
- Shared market configuration agrees across services.
- Sufficient memory, CPU and disk space are available.

Inspect image identifiers:

```bash
docker image inspect planck:dev \
    --format '{{.Id}}'

docker image inspect maxwell:dev \
    --format '{{.Id}}'
```

## Normal startup

For a clean live session, start Maxwell first:

```bash
docker compose up -d maxwell
docker compose logs --tail=30 maxwell
```

Wait for its listening message.

Start Planck:

```bash
docker compose up -d planck
docker compose logs --tail=30 planck
```

Wait for Planck to report `ready`.

Verify both containers:

```bash
docker compose ps
```

Container startup alone does not establish application
readiness or market-data synchronization.

## Recovery-enabled startup

Use the TCP recovery overlay consistently:

```bash
docker compose \
    -f compose.yaml \
    -f compose.recovery.yaml \
    up -d maxwell
```

Wait for Maxwell readiness before starting Planck:

```bash
docker compose \
    -f compose.yaml \
    -f compose.recovery.yaml \
    up -d planck
```

The recovery overlay replaces service command lists.

Do not accidentally recreate a recovery-enabled service
using only the base Compose configuration.

## Runtime health

Inspect application logs:

```bash
docker compose logs --tail=50 planck maxwell
```

Inspect resource usage:

```bash
docker stats --no-stream
```

A healthy converged live workload should exhibit:

- Expected accepted-order count.
- Continuing market-data publication.
- Expected upstream sequence progression.
- Synchronized Maxwell state.
- Internally consistent Maxwell books.
- No unexplained protocol errors.
- No unexplained engine stalls.
- No unexpected application exits.

Recovery counters can legitimately increase during
transport impairment.

Interpret counters relative to the workload phase.

## Graceful shutdown

Stop new workload submissions and allow outstanding
activity to converge.

For ordinary completed workloads:

```bash
docker compose stop maxwell
docker compose stop planck
```

Collect diagnostic evidence before removing containers:

```bash
mkdir -p artifacts/manual

docker compose logs --no-color planck \
    > artifacts/manual/planck.log

docker compose logs --no-color maxwell \
    > artifacts/manual/maxwell.log

docker compose ps -a \
    > artifacts/manual/containers.txt

docker compose config \
    > artifacts/manual/compose.resolved.yaml
```

Use a unique artifact directory for each operational run
when historical evidence must be retained.

Remove the stack:

```bash
docker compose --profile tools down --remove-orphans
```

For a recovery-enabled deployment, use both Compose files
for shutdown and cleanup.

## Nonempty book shutdown

Independent book tests deliberately preserve resting orders.

Keep the order-entry client connected until the required
book exports are complete.

Disconnecting the client prematurely can cause Planck to
cancel its resting orders.

Stop Maxwell before Planck and collect both exports from
the stopped containers.

Use the dedicated book test scripts rather than manually
reproducing their shutdown coordination.

## Restart policy

Automatic container restarts are disabled deliberately.

A Planck restart can reset its upstream sequence.

Maxwell does not yet establish restart epoch detection
or durable cross-session recovery.

For a clean restart:

1. Stop workload submissions.
2. Preserve application logs and relevant artifacts.
3. Stop Maxwell.
4. Stop Planck.
5. Remove the previous stack.
6. Start Maxwell.
7. Start Planck.
8. Verify a fresh synchronized session.

Do not assume restarting Planck alone is safe.

Restarting Maxwell against a running Planck may be
recoverable through UDP or TCP, depending on configuration,
history availability and recovery limits.

Use the tested recovery procedures.

## Troubleshooting

### Containers fail to start

```bash
docker compose ps -a
docker compose logs --tail=100 planck maxwell
docker compose config
```

Check image availability, configuration, memory limits,
network conflicts and application exit codes.

### Maxwell does not synchronize

Inspect:

- Planck published sequence.
- Maxwell next expected sequence.
- UDP retransmission requests.
- Refused recovery requests.
- TCP snapshot and replay activity.
- Rejected and foreign datagrams.
- Recovery deadlines.

A running process is not necessarily synchronized.

### UDP recovery is unavailable

Determine whether the requested range exceeds retained
history or Maxwell's recovery policy.

If TCP fallback is configured, inspect the recovery
endpoint and Planck recovery counters.

Without a usable recovery path, Maxwell is expected to
fail closed.

### TCP recovery fails

Check:

- Whether the recovery overlay is active.
- The configured recovery address and port.
- Network reachability.
- Snapshot and replay capacity.
- Recovery protocol errors.
- Timeouts and overruns.
- Recovery mirror event loss.

Preserve logs before attempting another recovery.

### Book comparison fails

Preserve all three CSV files:

```text
expected.csv
planck.csv
maxwell.csv
```

Determine whether the difference originates in the
workload, authoritative state, snapshot, replay or
live-event reconciliation.

Do not discard the evidence by immediately rerunning
the test.

### Harness reports address already in use

The controlled recovery harness uses:

| Port | Protocol |
|---|---|
| 39100 | UDP |
| 39102 | TCP |

Inspect the harness log and local socket state:

```bash
sudo ss -lntup | grep -E '39100|39102'
```

Also inspect TCP sockets that may remain in TIME-WAIT:

```bash
ss -tan | grep ':39102'
```

Check for leftover containers:

```bash
docker compose ps -a
```

A transient bind failure occurred when the replay and
concurrent-book tests were executed consecutively.

The concurrent-book test subsequently passed without
application modifications.

The exact socket lifecycle cause was not established.

Run the tests sequentially and allow the previous
harness to release its sockets.

Do not terminate unrelated processes or modify system-wide
TCP settings merely to make a test pass.

Future harness improvements should consider dynamically
allocated ports and explicit socket lifecycle management.

### Network fault tests fail

Verify local kernel support:

```bash
command -v tc
command -v nsenter
command -v ip
```

Inspect netem availability and sudo permissions.

Confirm that the Docker daemon is local and that the
target process belongs to the intended container.

Never apply namespace fault injection to an unverified
process or remote Docker host.

## Artifact retention

Artifacts are generated locally and excluded from Git.

Retain important runs with:

- Application revisions.
- Image identifiers.
- Resolved configuration.
- Application logs.
- Workload parameters.
- Benchmark statistics.
- Recovery counters.
- Independent verification results.

Logs are subject to rotation.

Collect them before removing containers.

## Operational security

The local reference deployment uses an internal Docker
bridge and does not publish service ports.

The application protocols should not be exposed directly
to the public Internet.

Future AWS deployments should use private networking,
restricted security groups and IAM-based administration.

Do not commit credentials, private keys, Terraform state
or generated environment secrets.

See [Deployment](deployment.md) for the proposed cloud
architecture.
