#!/usr/bin/env bash
#
# Faraday automated performance benchmark matrix.
#
# Executes independent load tests, preserves individual artifacts,
# and generates consolidated performance and resource statistics.
#
# Usage:
#   ./scripts/benchmark.sh
#
# Configuration:
#   BENCHMARK_ORDERS=1000000
#   BENCHMARK_WARMUP=10000
#   BENCHMARK_REPETITIONS=3
#   BENCHMARK_MATRIX="1:1 1:8 1:32 4:32 8:64 16:128 32:256"
#   BENCHMARK_TIMEOUT=1800
#   BENCHMARK_CONVERGENCE_TIMEOUT=120
#   BENCHMARK_MONITOR_INTERVAL=2
#   BENCHMARK_COOLDOWN=5
#   BENCHMARK_FAIL_FAST=1

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

ROOT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
readonly ROOT_DIR

ORDERS="${BENCHMARK_ORDERS:-1000000}"
WARMUP="${BENCHMARK_WARMUP:-10000}"
REPETITIONS="${BENCHMARK_REPETITIONS:-3}"
MATRIX="${BENCHMARK_MATRIX:-1:1 1:8 1:32 4:32 8:64 16:128 32:256}"
TIMEOUT="${BENCHMARK_TIMEOUT:-1800}"
CONVERGENCE_TIMEOUT="${BENCHMARK_CONVERGENCE_TIMEOUT:-120}"
MONITOR_INTERVAL="${BENCHMARK_MONITOR_INTERVAL:-2}"
COOLDOWN="${BENCHMARK_COOLDOWN:-5}"
FAIL_FAST="${BENCHMARK_FAIL_FAST:-1}"

RUN_ID="$(date -u '+%Y%m%dT%H%M%SZ')-$$"
readonly RUN_ID

ARTIFACT_DIR="${ROOT_DIR}/artifacts/benchmark/${RUN_ID}"
readonly ARTIFACT_DIR

RUNS_FILE="${ARTIFACT_DIR}/runs.tsv"
readonly RUNS_FILE

declare -a CONFIGURATIONS=()

TOTAL_RUNS=0
COMPLETED_RUNS=0
PASSED_RUNS=0
FAILED_RUNS=0

log() {
    printf '[faraday:benchmark] %s\n' "$*"
}

die() {
    log "ERROR: $*" >&2
    exit 1
}

require_command() {
    command -v "$1" >/dev/null 2>&1 ||
        die "Required command not found: $1"
}

require_positive_integer() {
    local name="$1"
    local value="$2"

    [[ "${value}" =~ ^[1-9][0-9]*$ ]] ||
        die "${name} must be a positive integer: ${value}"
}

require_nonnegative_integer() {
    local name="$1"
    local value="$2"

    [[ "${value}" =~ ^(0|[1-9][0-9]*)$ ]] ||
        die "${name} must be a nonnegative integer: ${value}"
}

validate_configuration() {
    local configuration
    local sessions
    local window

    require_positive_integer "Orders" "${ORDERS}"
    require_nonnegative_integer "Warmup" "${WARMUP}"
    require_positive_integer "Repetitions" "${REPETITIONS}"
    require_positive_integer "Timeout" "${TIMEOUT}"
    require_positive_integer "Convergence timeout" \
        "${CONVERGENCE_TIMEOUT}"
    require_positive_integer "Monitoring interval" \
        "${MONITOR_INTERVAL}"
    require_nonnegative_integer "Cooldown" "${COOLDOWN}"

    [[ "${FAIL_FAST}" == "0" || "${FAIL_FAST}" == "1" ]] ||
        die "BENCHMARK_FAIL_FAST must be 0 or 1"

    read -r -a CONFIGURATIONS <<< "${MATRIX}"

    ((${#CONFIGURATIONS[@]} > 0)) ||
        die "Benchmark matrix is empty"

    local -A seen=()

    for configuration in "${CONFIGURATIONS[@]}"; do
        [[ "${configuration}" =~ ^([1-9][0-9]*):([1-9][0-9]*)$ ]] ||
            die "Invalid matrix entry: ${configuration}"

        sessions="${BASH_REMATCH[1]}"
        window="${BASH_REMATCH[2]}"

        ((sessions <= 64)) ||
            die "Session count exceeds 64: ${sessions}"

        [[ -z "${seen[${configuration}]:-}" ]] ||
            die "Duplicate matrix entry: ${configuration}"

        seen["${configuration}"]=1

        log "Configuration: sessions=${sessions}, window=${window}"
    done

    TOTAL_RUNS=$((${#CONFIGURATIONS[@]} * REPETITIONS))
}

initialize() {
    require_command docker
    require_command python3
    require_command awk
    require_command tee
    require_command date
    require_command sleep
    require_command uname

    [[ -x "${SCRIPT_DIR}/load-test.sh" ]] ||
        die "load-test.sh is missing or not executable"

    cd "${ROOT_DIR}" ||
        die "Cannot enter repository root"

    docker info >/dev/null 2>&1 ||
        die "Docker daemon is unavailable"

    docker compose config --quiet ||
        die "Invalid Docker Compose configuration"

    local existing

    existing="$(docker compose --profile tools ps -a -q)" ||
        die "Unable to inspect Compose containers"

    [[ -z "${existing}" ]] ||
        die "Existing Compose containers detected; stop them first"

    validate_configuration

    mkdir -p "${ARTIFACT_DIR}/logs"

    printf 'sessions\twindow\trepetition\texit_code\tartifact_dir\tlog_file\n' \
        > "${RUNS_FILE}"

    {
        printf 'orders=%s\n' "${ORDERS}"
        printf 'warmup=%s\n' "${WARMUP}"
        printf 'repetitions=%s\n' "${REPETITIONS}"
        printf 'matrix=%s\n' "${MATRIX}"
        printf 'timeout_seconds=%s\n' "${TIMEOUT}"
        printf 'convergence_timeout_seconds=%s\n' \
            "${CONVERGENCE_TIMEOUT}"
        printf 'monitor_interval_seconds=%s\n' \
            "${MONITOR_INTERVAL}"
        printf 'cooldown_seconds=%s\n' "${COOLDOWN}"
        printf 'fail_fast=%s\n' "${FAIL_FAST}"
    } > "${ARTIFACT_DIR}/configuration.env"

    {
        printf 'Benchmark run: %s\n\n' "${RUN_ID}"

        printf '%s\n' '=== Host ==='
        uname -a

        if command -v lscpu >/dev/null 2>&1; then
            lscpu
        fi

        printf '\n%s\n' '=== Docker ==='
        docker version

        printf '\n%s\n' '=== Docker Compose ==='
        docker compose version

        printf '\n%s\n' '=== Python ==='
        python3 --version

        printf '\n%s\n' '=== Configured images ==='
        docker compose config --images

        printf '\n%s\n' '=== Image identities ==='

        while IFS= read -r image; do
            [[ -n "${image}" ]] || continue

            docker image inspect \
                --format '{{.Id}} {{json .Config.Labels}}' \
                "${image}" || true
        done < <(docker compose config --images)

        if [[ -f "${ROOT_DIR}/versions.env" ]]; then
            printf '\n%s\n' '=== Source versions ==='
            cat "${ROOT_DIR}/versions.env"
        fi

        if command -v git >/dev/null 2>&1; then
            printf '\n%s\n' '=== Faraday revision ==='
            git rev-parse HEAD || true

            printf '\n%s\n' '=== Faraday working tree ==='
            git status --short || true
        fi

    } > "${ARTIFACT_DIR}/environment.txt" 2>&1

    docker compose config \
        > "${ARTIFACT_DIR}/compose.resolved.yaml"

    log "Run ID: ${RUN_ID}"
    log "Artifacts: ${ARTIFACT_DIR}"
    log "Timed orders per run: ${ORDERS}"
    log "Warmup orders per run: ${WARMUP}"
    log "Repetitions: ${REPETITIONS}"
    log "Total benchmark runs: ${TOTAL_RUNS}"
    log "Total timed orders: $((TOTAL_RUNS * ORDERS))"
}

run_benchmark() {
    local sessions="$1"
    local window="$2"
    local repetition="$3"

    local name="s${sessions}-w${window}-r${repetition}"
    local log_file="${ARTIFACT_DIR}/logs/${name}.log"
    local child_artifacts=""
    local rc=0

    log "=================================================="
    log "Run $((COMPLETED_RUNS + 1))/${TOTAL_RUNS}"
    log "Sessions: ${sessions}"
    log "Window: ${window}"
    log "Repetition: ${repetition}/${REPETITIONS}"
    log "Log: ${log_file}"
    log "=================================================="

    TEST_ORDERS="${ORDERS}" \
    TEST_WARMUP="${WARMUP}" \
    TEST_SESSIONS="${sessions}" \
    TEST_WINDOW="${window}" \
    TEST_TIMEOUT="${TIMEOUT}" \
    TEST_CONVERGENCE_TIMEOUT="${CONVERGENCE_TIMEOUT}" \
    TEST_MONITOR_INTERVAL="${MONITOR_INTERVAL}" \
        "${SCRIPT_DIR}/load-test.sh" 2>&1 |
        tee "${log_file}" || rc=$?

    child_artifacts="$(
        awk '
            /^\[faraday:load\] Artifacts: / {
                sub(/^\[faraday:load\] Artifacts: /, "")
                path = $0
            }
            END {
                if (path != "") {
                    print path
                }
            }
        ' "${log_file}"
    )"

    if ((rc == 0)); then
        if [[ -z "${child_artifacts}" ||
              ! -f "${child_artifacts}/results.env" ||
              ! -f "${child_artifacts}/benchmark.txt" ]]; then
            log "ERROR: Successful run is missing required artifacts"
            rc=1
        fi
    fi

    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
        "${sessions}" \
        "${window}" \
        "${repetition}" \
        "${rc}" \
        "${child_artifacts}" \
        "${log_file}" >> "${RUNS_FILE}"

    COMPLETED_RUNS=$((COMPLETED_RUNS + 1))

    if ((rc == 0)); then
        PASSED_RUNS=$((PASSED_RUNS + 1))
        log "Benchmark ${name}: PASSED"
    else
        FAILED_RUNS=$((FAILED_RUNS + 1))
        log "Benchmark ${name}: FAILED (exit ${rc})"
    fi

    log "Completed: ${COMPLETED_RUNS}/${TOTAL_RUNS}"
    log "Passed: ${PASSED_RUNS}"
    log "Failed: ${FAILED_RUNS}"

    return "${rc}"
}

generate_reports() {
    log "Generating consolidated benchmark reports"

    python3 - "${ARTIFACT_DIR}" <<'PYTHON'
import csv
import json
import re
import statistics
import sys

from collections import defaultdict
from pathlib import Path


root = Path(sys.argv[1])

LATENCY_FIELDS = (
    "min_ns",
    "p50_ns",
    "p90_ns",
    "p99_ns",
    "p999_ns",
    "p9999_ns",
    "max_ns",
)

SERVICES = (
    "planck",
    "maxwell",
    "loadgen",
)

RESOURCE_FIELDS = tuple(
    f"{service}_{metric}"
    for service in SERVICES
    for metric in (
        "cpu_mean_pct",
        "cpu_peak_pct",
        "memory_mean_mib",
        "memory_peak_mib",
        "resource_samples",
    )
)


def read_env(path):
    """Read key-value results without executing shell content."""
    values = {}

    for line in path.read_text().splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            values[key] = value

    return values


def memory_mib(value):
    """Convert Docker memory units to MiB."""
    used = value.split("/", 1)[0].strip()

    match = re.fullmatch(
        r"([0-9]+(?:\.[0-9]+)?)\s*"
        r"(B|kB|KB|KiB|MB|MiB|GB|GiB|TB|TiB)",
        used,
    )

    if match is None:
        raise ValueError(f"Invalid memory value: {value}")

    amount = float(match.group(1))
    unit = match.group(2)

    factors = {
        "B": 1 / 1048576,
        "kB": 1000 / 1048576,
        "KB": 1000 / 1048576,
        "KiB": 1 / 1024,
        "MB": 1000000 / 1048576,
        "MiB": 1,
        "GB": 1000000000 / 1048576,
        "GiB": 1024,
        "TB": 1000000000000 / 1048576,
        "TiB": 1048576,
    }

    return amount * factors[unit]


def identify_service(name):
    for service in SERVICES:
        if f"-{service}-" in name:
            return service

    return None


def parse_resources(path):
    result = {}
    samples = defaultdict(list)
    malformed = 0

    if path.is_file():
        for line in path.read_text().splitlines():
            if not line.strip():
                continue

            try:
                record = json.loads(line)
                stats = record["stats"]

                service = identify_service(stats["Name"])

                if service is None:
                    continue

                cpu = float(stats["CPUPerc"].rstrip("%"))
                memory = memory_mib(stats["MemUsage"])

                samples[service].append((cpu, memory))

            except (ValueError, KeyError, TypeError):
                malformed += 1

    for service in SERVICES:
        values = samples[service]

        result[f"{service}_resource_samples"] = len(values)

        if not values:
            continue

        cpu_values = [item[0] for item in values]
        memory_values = [item[1] for item in values]

        result[f"{service}_cpu_mean_pct"] = round(
            statistics.mean(cpu_values), 3
        )

        result[f"{service}_cpu_peak_pct"] = max(cpu_values)

        result[f"{service}_memory_mean_mib"] = round(
            statistics.mean(memory_values), 3
        )

        result[f"{service}_memory_peak_mib"] = round(
            max(memory_values), 3
        )

    result["malformed_resource_records"] = malformed

    return result


def parse_native_benchmark(path):
    result = {}

    for line in path.read_text().splitlines():
        match = re.search(
            r"(\d+) orders timed in "
            r"([0-9.]+) s "
            r"\((\d+) a second\)",
            line,
        )

        if match:
            result["native_timed_orders"] = int(match.group(1))
            result["native_elapsed_seconds"] = float(match.group(2))
            result["orders_per_second"] = int(match.group(3))

        if line.startswith("order.sent_to_answer"):
            fields = line.split()

            if len(fields) != 9:
                raise ValueError(
                    f"Unexpected latency row: {line}"
                )

            result["latency_samples"] = int(fields[1])

            for key, value in zip(LATENCY_FIELDS, fields[2:]):
                result[key] = float(value)

    required = (
        "native_timed_orders",
        "native_elapsed_seconds",
        "orders_per_second",
        "latency_samples",
        *LATENCY_FIELDS,
    )

    missing = [key for key in required if key not in result]

    if missing:
        raise ValueError(
            "Missing benchmark fields: " + ", ".join(missing)
        )

    return result


def write_csv(path, rows, fields):
    with path.open("w", newline="") as output:
        writer = csv.DictWriter(
            output,
            fieldnames=fields,
            extrasaction="ignore",
        )

        writer.writeheader()
        writer.writerows(rows)


with (root / "runs.tsv").open(newline="") as source:
    runs = list(csv.DictReader(source, delimiter="\t"))


rows = []

for run in runs:
    row = {
        "sessions": int(run["sessions"]),
        "window": int(run["window"]),
        "repetition": int(run["repetition"]),
        "exit_code": int(run["exit_code"]),
        "artifact_dir": run["artifact_dir"],
        "log_file": run["log_file"],
        "status": "failed",
        "error": "",
    }

    if row["exit_code"] != 0:
        row["error"] = "Load test failed"
        rows.append(row)
        continue

    try:
        artifacts = Path(run["artifact_dir"])

        results = read_env(artifacts / "results.env")

        if results.get("result") != "passed":
            raise ValueError("Missing successful result marker")

        row.update(results)
        row.update(
            parse_native_benchmark(
                artifacts / "benchmark.txt"
            )
        )

        row.update(
            parse_resources(
                artifacts / "resources.jsonl"
            )
        )

        if int(row["timed_orders"]) != row["native_timed_orders"]:
            raise ValueError("Native order count mismatch")

        if row["latency_samples"] != row["native_timed_orders"]:
            raise ValueError("Latency sample count mismatch")

        if int(row["accepted_orders"]) != int(row["expected_orders"]):
            raise ValueError("Accepted order count mismatch")

        if int(row["published_events"]) != int(row["consumed_events"]):
            raise ValueError("Market data event count mismatch")

        row["status"] = "passed"

    except (OSError, ValueError, KeyError, TypeError) as error:
        row["status"] = "report_error"
        row["error"] = str(error)

    rows.append(row)


fields = [
    "sessions",
    "window",
    "repetition",
    "status",
    "exit_code",
    "timed_orders",
    "warmup_orders",
    "accepted_orders",
    "executed_trades",
    "published_events",
    "consumed_events",
    "native_elapsed_seconds",
    "elapsed_seconds",
    "orders_per_second",
    "latency_samples",
    *LATENCY_FIELDS,
    "retransmission_requests",
    "resynchronizations",
    "duplicate_events",
    "feed_send_failures",
    "engine_stalls",
    "synchronized",
    "books_consistent",
    *RESOURCE_FIELDS,
    "malformed_resource_records",
    "artifact_dir",
    "log_file",
    "error",
]

write_csv(root / "results.csv", rows, fields)


groups = defaultdict(list)

for row in rows:
    key = (int(row["sessions"]), int(row["window"]))
    groups[key].append(row)


summary = []

for (sessions, window), group in groups.items():
    passed = [
        row for row in group
        if row["status"] == "passed"
    ]

    item = {
        "sessions": sessions,
        "window": window,
        "runs": len(group),
        "passed": len(passed),
        "failed": len(group) - len(passed),
    }

    if passed:
        rates = [
            float(row["orders_per_second"])
            for row in passed
        ]

        item["throughput_min"] = min(rates)
        item["throughput_max"] = max(rates)

        item["throughput_median"] = statistics.median(rates)
        item["throughput_mean"] = round(
            statistics.mean(rates), 2
        )

        item["throughput_stdev"] = round(
            statistics.stdev(rates), 2
        ) if len(rates) > 1 else ""

        for field in LATENCY_FIELDS:
            values = [
                float(row[field])
                for row in passed
            ]

            item[f"median_{field}"] = round(
                statistics.median(values), 3
            )

        item["worst_max_ns"] = max(
            float(row["max_ns"])
            for row in passed
        )

        for service in SERVICES:
            field = f"{service}_memory_peak_mib"

            values = [
                float(row[field])
                for row in passed
                if field in row
            ]

            if values:
                item[field] = max(values)

            field = f"{service}_cpu_mean_pct"

            values = [
                float(row[field])
                for row in passed
                if field in row
            ]

            if values:
                item[f"median_{field}"] = round(
                    statistics.median(values), 3
                )

    summary.append(item)


summary.sort(
    key=lambda item: (
        item["failed"] == 0,
        item.get("throughput_median", 0),
    ),
    reverse=True,
)

summary_fields = [
    "sessions",
    "window",
    "runs",
    "passed",
    "failed",
    "throughput_min",
    "throughput_max",
    "throughput_median",
    "throughput_mean",
    "throughput_stdev",
    *(f"median_{field}" for field in LATENCY_FIELDS),
    "worst_max_ns",
    *(f"{service}_memory_peak_mib" for service in SERVICES),
    *(f"median_{service}_cpu_mean_pct" for service in SERVICES),
]

write_csv(
    root / "summary.csv",
    summary,
    summary_fields,
)


def format_value(value, divisor=1):
    if value is None or value == "":
        return "-"

    return f"{float(value) / divisor:,.2f}"


report = [
    "",
    "Faraday Benchmark Summary",
    "=" * 92,
    (
        f"{'Sessions':>8}"
        f"{'Window':>8}"
        f"{'Passed':>9}"
        f"{'Median ops/s':>15}"
        f"{'P50 us':>11}"
        f"{'P99 us':>11}"
        f"{'P99.9 us':>12}"
        f"{'P99.99 us':>13}"
    ),
    "-" * 92,
]

for item in summary:
    passed = f"{item['passed']}/{item['runs']}"

    report.append(
        f"{item['sessions']:>8}"
        f"{item['window']:>8}"
        f"{passed:>9}"
        f"{format_value(item.get('throughput_median')):>15}"
        f"{format_value(item.get('median_p50_ns'), 1000):>11}"
        f"{format_value(item.get('median_p99_ns'), 1000):>11}"
        f"{format_value(item.get('median_p999_ns'), 1000):>12}"
        f"{format_value(item.get('median_p9999_ns'), 1000):>13}"
    )

report.extend([
    "=" * 92,
    "",
    "Latency values are medians of per-run percentiles.",
    "They are not pooled latency percentiles.",
    "Throughput is measured in timed new orders per second.",
    "CPU averages are arithmetic means of sampled Docker statistics.",
    "Memory peaks are sampled maxima, not continuous high-water marks.",
    "",
])

report_text = "\n".join(report)

(root / "summary.txt").write_text(report_text + "\n")

print(report_text)

report_errors = [
    row for row in rows
    if row["status"] == "report_error"
]

if report_errors:
    for row in report_errors:
        print(
            "Report error:",
            row["artifact_dir"],
            row["error"],
            file=sys.stderr,
        )

    sys.exit(1)
PYTHON
}

finalize() {
    local rc=$?

    trap - EXIT

    if [[ -f "${RUNS_FILE}" ]]; then
        if ! generate_reports; then
            log "ERROR: Benchmark report generation failed"

            if ((rc == 0)); then
                rc=1
            fi
        fi

        {
            printf 'planned_runs=%s\n' "${TOTAL_RUNS}"
            printf 'completed_runs=%s\n' "${COMPLETED_RUNS}"
            printf 'passed_runs=%s\n' "${PASSED_RUNS}"
            printf 'failed_runs=%s\n' "${FAILED_RUNS}"
            printf 'exit_code=%s\n' "${rc}"

            if ((rc == 0 && COMPLETED_RUNS == TOTAL_RUNS)); then
                printf 'result=passed\n'
            else
                printf 'result=failed\n'
            fi
        } > "${ARTIFACT_DIR}/status.env"

        log "=================================================="
        log "Planned runs: ${TOTAL_RUNS}"
        log "Completed runs: ${COMPLETED_RUNS}"
        log "Passed runs: ${PASSED_RUNS}"
        log "Failed runs: ${FAILED_RUNS}"
        log "Artifacts: ${ARTIFACT_DIR}"
        log "Individual results: ${ARTIFACT_DIR}/results.csv"
        log "Aggregate results: ${ARTIFACT_DIR}/summary.csv"
        log "Readable summary: ${ARTIFACT_DIR}/summary.txt"

        if ((rc == 0)); then
            log "BENCHMARK MATRIX PASSED"
        else
            log "BENCHMARK MATRIX FAILED"
        fi

        log "=================================================="
    fi

    exit "${rc}"
}

main() {
    initialize

    trap finalize EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    local configuration
    local sessions
    local window
    local repetition

    for configuration in "${CONFIGURATIONS[@]}"; do
        sessions="${configuration%%:*}"
        window="${configuration##*:}"

        for ((repetition = 1;
              repetition <= REPETITIONS;
              repetition++)); do

            if ! run_benchmark \
                "${sessions}" \
                "${window}" \
                "${repetition}"; then

                if [[ "${FAIL_FAST}" == "1" ]]; then
                    die "Stopping after failed benchmark"
                fi
            fi

            if ((COMPLETED_RUNS < TOTAL_RUNS && COOLDOWN > 0)); then
                log "Cooling down for ${COOLDOWN}s"
                sleep "${COOLDOWN}"
            fi
        done
    done

    ((FAILED_RUNS == 0)) ||
        die "${FAILED_RUNS} benchmark runs failed"

    log "All benchmark workloads completed successfully"
}

main "$@"
