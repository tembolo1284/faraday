cat > docs/benchmarks.md <<'EOF'
# Benchmarks

[Home](../README.md)

## Reference environment

Historical measurements were collected using:

| Component | Configuration |
|---|---|
| Host environment | Ubuntu under WSL2 |
| Deployment | Docker Engine and Compose |
| Logical CPUs | 32 |
| Memory available to Docker | Approximately 46.65 GiB |
| Matching shards | 1 |
| Market instruments | 8 |
| Workload model | Closed loop |
| Transport | TCP order entry, UDP market data |

These are local workload measurements, not bare-metal
matching latency or AWS results.

The performance matrix predates the final TCP recovery
integration.

Rerun it on the final application pins before claiming
equivalent performance for that build.

## Benchmark matrix

Run ID: `20261129T155906Z-191194`

All 21 runs passed.

Each run submitted 1,000,000 timed orders plus 10,000
warmup orders.

The following values are medians of per-run statistics,
not pooled percentiles.

| Sessions:window | Orders/s | P50 us | P99 us | P99.9 us | P99.99 us |
|---|---:|---:|---:|---:|---:|
| 1:1 | 3438 | 278.34 | 442.49 | 685.15 | 970.63 |
| 1:8 | 26841 | 264.07 | 421.08 | 542.41 | 899.26 |
| 1:32 | 99248 | 256.93 | 428.22 | 528.14 | 742.25 |
| 4:32 | 129820 | 256.93 | 528.14 | 656.60 | 1284.66 |
| 8:64 | 122290 | 335.44 | 670.88 | 827.89 | 1455.95 |
| 16:128 | 98880 | 378.26 | 913.54 | 1141.92 | 1455.95 |
| 32:256 | 86619 | 585.23 | 1113.37 | 1484.49 | 1712.88 |

### Reference profiles

| Profile | Sessions:window | Purpose |
|---|---|---|
| Serial | 1:1 | Basic round-trip baseline |
| Latency/throughput balance | 1:32 | High throughput with relatively low tail latency |
| Throughput | 4:32 | Highest observed median throughput |

Increasing concurrency beyond 4:32 did not improve
throughput in this environment.

Additional concurrency may increase scheduling overhead,
queueing and contention.

The benchmark does not independently identify which of
these mechanisms caused the observed degradation.

## Sustained workloads

| Metric | Stress | Endurance |
|---|---:|---:|
| Timed orders | 10000000 | 100000000 |
| Accepted including warmup | 10050000 | 100100000 |
| Trades | 3629747 | 36165210 |
| Published events | 17712651 | 176416869 |
| Timed duration (seconds) | 77.937 | 778.399 |
| Orders/s | 128308 | 128469 |
| P50 (us) | 256.93 | 256.93 |
| P99 (us) | 528.14 | 528.14 |
| P99.9 (us) | 656.60 | 656.60 |
| P99.99 (us) | 1256.11 | 1084.82 |
| Maximum (ms) | 6.113 | 14.286 |

### Artifact locations

Stress:

```text
artifacts/load/20261129T152347Z-128378/
```

Endurance:

```text
artifacts/load/20261129T152738Z-136238/
```

Both runs reported:

- Zero retransmissions.
- Zero duplicate events.
- Zero engine stalls.
- Synchronized and internally consistent books.
- Zero remaining resting orders.
- Clean application exits.

Too-late cancels are engine command rejections, not
rejected new orders.

## Understanding latency

The `order.sent_to_answer` statistic measures the order-entry
round trip observed by loadgen.

It includes transport, scheduling, queueing and processing.

It is not an isolated measurement of matching-engine execution.

### Percentiles

| Statistic | Interpretation |
|---|---|
| Minimum | Fastest observed sample |
| P50 | Median latency |
| P90 | Approximately 90% of samples at or below this value |
| P99 | Approximately 99% of samples at or below this value |
| P99.9 | Approximately 99.9% of samples at or below this value |
| P99.99 | Approximately 99.99% of samples at or below this value |
| Maximum | Slowest observed sample |

For the 100-million-order endurance run:

| Percentile | Latency | Approximate samples in slower tail |
|---|---:|---:|
| P50 | 256.93 us | 50000000 |
| P99 | 528.14 us | 1000000 |
| P99.9 | 656.60 us | 100000 |
| P99.99 | 1084.82 us | 10000 |

These tail counts are illustrative. Histogram quantization
and tied observations affect exact counts.

### Unit conversions

```text
1 microsecond = 1000 nanoseconds
1 millisecond = 1000 microseconds
1 second      = 1000 milliseconds
```

Histogram quantization limits the meaningful precision
of reported percentiles.

Maximum latency is sensitive to isolated scheduling stalls
and other rare delays.

## Throughput interpretation

Closed-loop throughput is achieved throughput, not proven
maximum system capacity.

A closed-loop client limits outstanding requests and
responds to server latency.

An independently paced workload is needed to characterize
overload behavior and saturation more thoroughly.

Timed throughput excludes warmup and orchestration time.

Count-based endurance is not equivalent to a 24-hour soak.

## Resource measurements

CPU and memory measurements are sampled.

They are not exact instantaneous peaks.

Docker CPU percentages can exceed 100% when a process
uses more than one logical CPU.

The progress and resource monitors sample independently.

Asynchronous observations can produce transient negative
market-data lag.

Do not interpret a single negative sample as proof of a
sequence integrity failure.

## Reproduction

```bash
BENCHMARK_ORDERS=1000000 \
BENCHMARK_WARMUP=10000 \
BENCHMARK_REPETITIONS=3 \
BENCHMARK_MATRIX='1:1 1:8 1:32 4:32 8:64 16:128 32:256' \
./scripts/benchmark.sh
```

Preserve:

- `runs.tsv`
- `results.csv`
- `summary.csv`
- `summary.txt`
- Environment information.
- Resolved Compose configuration.
- Individual workload artifacts.

## Comparing results

Compare only equivalent workloads, application revisions,
host configurations and monitoring settings.

Do not average percentiles to derive pooled distributions.

A median of per-run P99 values is not the P99 of all
individual observations combined.

Future AWS benchmarks must be recorded separately from
the local Docker/WSL baseline.
EOF
