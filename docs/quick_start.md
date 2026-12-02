cat > docs/quick_start.md <<'EOF'
# Quick start

[Home](../README.md)

## Prerequisites

Use Linux or WSL2 with a locally accessible Docker daemon.

Required tools:

- Docker Engine and Docker Compose
- Git
- Bash
- Python 3
- Standard GNU utilities (`awk`, `grep`, `timeout`, `date`)

ShellCheck is recommended.

Network fault tests additionally require `sudo`, `nsenter`, `ip`, `tc` and kernel netem support.

Docker Desktop or remote daemons may not expose the required bridge or namespace locally. Do not run namespace fault tests against a remote daemon.

## Build

```bash
cd ~/cpp-workspace/faraday

cp -n .env.example .env

docker info
docker compose version

./scripts/bootstrap.sh
./scripts/build.sh

docker compose config --quiet
```

Bootstrap clones pinned commits into `sources/`, checks origin and rejects dirty checkouts.

Build produces local `planck:dev` and `maxwell:dev` images by default.

No host C++ or Rust compiler is needed for the Docker build. Check that image names in `.env` match the manifest.

## Validate the images

```bash
docker run --rm planck:dev --help
docker run --rm maxwell:dev --self-check

./scripts/smoke-test.sh
```

The smoke test owns its stack, runs a workload, verifies convergence and exits, and saves logs under `artifacts/smoke/`.

Do not leave a manual stack running when launching automated tests.

## Manual live deployment

Start Maxwell first:

```bash
docker compose up -d maxwell
docker compose logs maxwell
```

Wait for the Maxwell listening message.

Start Planck:

```bash
docker compose up -d planck
docker compose logs planck
```

Wait for Planck to report `ready` before submitting orders.

## Submit a workload

```bash
timeout 120s docker compose run \
    --rm \
    -T \
    --interactive=false \
    loadgen </dev/null
```

Inspect application state:

```bash
docker compose logs --tail=30 planck maxwell
docker compose ps
```

## Graceful shutdown

Stop Maxwell before Planck after the workload has converged.

```bash
docker compose stop maxwell
docker compose stop planck

docker compose --profile tools down --remove-orphans
```

## Enable TCP recovery

For TCP recovery, use the recovery Compose overlay.

```bash
docker compose \
    -f compose.yaml \
    -f compose.recovery.yaml \
    config --quiet
```

Start the services:

```bash
docker compose \
    -f compose.yaml \
    -f compose.recovery.yaml \
    up -d maxwell
```

Wait for Maxwell readiness, then start Planck:

```bash
docker compose \
    -f compose.yaml \
    -f compose.recovery.yaml \
    up -d planck
```

Use the same Compose file arguments for subsequent commands, including workload execution and shutdown.

Do not mix deployment variants within one manual run. The overlay replaces service command lists.

## Next tests

```bash
./scripts/recovery-test.sh
./scripts/resumption-test.sh
./scripts/tcp-recovery-test.sh
./scripts/tcp-recovery-udp-preferred-test.sh
```

Run tests sequentially.

See [Testing](testing.md) for all profiles and
[Operations](operations.md) for cleanup and troubleshooting.
EOF
