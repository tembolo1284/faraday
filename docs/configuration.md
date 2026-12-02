cat > docs/configuration.md <<'EOF'
# Configuration

[Home](../README.md)

## Version control

`versions.env` is the application source manifest.

The reviewed application revisions are:

| Application | Git revision |
|---|---|
| Planck | `562e2460570b4b5a82f1b960a016028ae31fad73` |
| Maxwell | `633c651f3a38cb32e3d3a77678fd7b8b81a76f98` |

The default image configuration is:

| Variable | Default |
|---|---|
| `PLANCK_IMAGE` | planck:dev |
| `MAXWELL_IMAGE` | maxwell:dev |
| `TARGET_PLATFORM` | linux/amd64 |

The Maxwell lockfile also pins its Planck wire dependency.

Change pins deliberately, bootstrap, rebuild and rerun regression tests.

Local image tags are mutable. Record actual image IDs for benchmark comparisons.

## Compose environment

Copy `.env.example` to `.env`:

```bash
cp -n .env.example .env
```

Shell environment overrides may take precedence over `.env`.

Inspect the effective configuration:

```bash
docker compose config
docker compose config --environment
```

For TCP recovery:

```bash
docker compose \
    -f compose.yaml \
    -f compose.recovery.yaml \
    config
```

## Network configuration

| Variable | Default |
|---|---|
| `COMPOSE_PROJECT_NAME` | faraday |
| `FARADAY_SUBNET` | 172.28.0.0/24 |
| `PLANCK_IP` | 172.28.0.10 |
| `MAXWELL_IP` | 172.28.0.20 |
| `LOADGEN_IP` | 172.28.0.30 |
| `PLANCK_ORDER_PORT` | 9000 TCP |
| `PLANCK_RETRANSMIT_PORT` | 30000 UDP |
| `MAXWELL_FEED_PORT` | 9100 UDP |
| `PLANCK_RECOVERY_PORT` | 30002 TCP |

The TCP recovery port is enabled by the recovery overlay.

All service addresses must belong to the configured subnet and must not conflict with other local networks.

## Shared market configuration

| Variable | Default |
|---|---|
| `MARKET_SYMBOLS` | 8 |
| `MARKET_BAND_LOW` | 0 |
| `MARKET_BAND_TICKS` | 65536 |

Shared market configuration must agree between applications and clients.

## Planck configuration

| Variable | Default |
|---|---|
| `PLANCK_SHARDS` | 1 |
| `PLANCK_MAX_ORDERS` | 1048576 |
| `PLANCK_STATS_SECONDS` | 1 |
| `PLANCK_HUGE_PAGES` | off |
| `PLANCK_IDLE_MODE` | sleep |

The reference integration configuration uses one matching shard.

Changing the number of shards requires additional validation, particularly for recovery and sequence ownership.

## Maxwell configuration

| Variable | Default |
|---|---|
| `MAXWELL_STREAM_ID` | 0 |
| `MAXWELL_MAX_ORDERS` | 65536 |
| `MAXWELL_REQUEST_BATCH` | 128 |
| `MAXWELL_STATUS_INTERVAL_MS` | 1000 |

Capacity limits in Planck and Maxwell need not have identical semantics. Do not assume equal numbers imply equal capacity.

## Load generator configuration

| Variable | Default |
|---|---|
| `LOADGEN_ORDERS` | 20000 |
| `LOADGEN_WARMUP` | 1000 |
| `LOADGEN_SESSIONS` | 1 |
| `LOADGEN_WINDOW` | 1 |
| `LOADGEN_CROSS` | 20 |
| `LOADGEN_DEPTH` | 1000 |
| `LOADGEN_CLIENT_ID` | 1000 |

`LOADGEN_ORDERS` is the total timed workload, not orders per session.

Expected accepted orders are:

```text
expected_accepted = timed_orders + warmup_orders
```

The number of sessions controls workload concurrency.

The window controls the number of outstanding order submissions permitted by the load generator.

See [Benchmarks](benchmarks.md) for the effect of sessions and windows on throughput and latency.

## Test timeouts

Common helper defaults:

| Variable | Default |
|---|---|
| `STARTUP_TIMEOUT_SECONDS` | 30 |
| `CONVERGENCE_TIMEOUT_SECONDS` | 30 |
| `RECOVERY_TIMEOUT_SECONDS` | 120 |
| `SHUTDOWN_TIMEOUT_SECONDS` | 15 |
| `LOADGEN_TIMEOUT_SECONDS` | 120 |

All values are expressed in seconds.

Individual scripts may override these defaults.

## Recovery limits

| Limit | Value |
|---|---:|
| Planck UDP retransmission history | 65536 events |
| Maxwell tested UDP gap limit | 100000 events |
| Default UDP request batch | 128 events |

`PLANCK_HISTORY_CAPACITY` in the test helper is an expectation, not a mechanism to resize the engine.

TCP recovery has separate application-side bounds and deadlines.

See [Recovery](recovery.md) for recovery behavior and failure semantics.

## Changing configuration

The recovery overlay duplicates command lists. Update both Compose files when changing common service arguments.

Inspect the resolved overlay before running.

After changing application versions or shared market configuration:

1. Validate the Compose configuration.
2. Bootstrap and rebuild if application revisions changed.
3. Run the smoke test.
4. Run the relevant recovery regression tests.
5. Record the effective configuration with benchmark results.

Do not compare performance measurements without accounting for differences in application revisions, workload parameters and execution environment.
EOF
