#!/usr/bin/env bash
#
# Faraday high-volume stress test.
#
# Default workload:
#   10,000,000 timed orders
#       50,000 warmup orders
#            4 sessions
#           32 outstanding-order window
#
# Usage:
#   ./scripts/stress-test.sh
#
# Optional configuration:
#   STRESS_ORDERS=10000000
#   STRESS_WARMUP=50000
#   STRESS_SESSIONS=4
#   STRESS_WINDOW=32
#   STRESS_TIMEOUT=1800
#   STRESS_CONVERGENCE_TIMEOUT=120
#   STRESS_MONITOR_INTERVAL=1

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

LOAD_TEST="${SCRIPT_DIR}/load-test.sh"
readonly LOAD_TEST

log() {
    printf '[faraday:stress] %s\n' "$*"
}

die() {
    log "ERROR: $*" >&2
    exit 1
}

configure_stress_test() {
    export TEST_ORDERS="${STRESS_ORDERS:-10000000}"
    export TEST_WARMUP="${STRESS_WARMUP:-50000}"
    export TEST_SESSIONS="${STRESS_SESSIONS:-4}"
    export TEST_WINDOW="${STRESS_WINDOW:-32}"
    export TEST_TIMEOUT="${STRESS_TIMEOUT:-1800}"
    export TEST_CONVERGENCE_TIMEOUT="${STRESS_CONVERGENCE_TIMEOUT:-120}"
    export TEST_MONITOR_INTERVAL="${STRESS_MONITOR_INTERVAL:-1}"
}

report_configuration() {
    log "=================================================="
    log "Faraday stress test"
    log "=================================================="
    log "Timed orders: ${TEST_ORDERS}"
    log "Warmup orders: ${TEST_WARMUP}"
    log "Sessions: ${TEST_SESSIONS}"
    log "Window: ${TEST_WINDOW}"
    log "Workload timeout: ${TEST_TIMEOUT}s"
    log "Convergence timeout: ${TEST_CONVERGENCE_TIMEOUT}s"
    log "Monitoring interval: ${TEST_MONITOR_INTERVAL}s"
    log "=================================================="
}

main() {
    [[ -x "${LOAD_TEST}" ]] ||
        die "load-test.sh is missing or not executable"

    (($# == 0)) ||
        die "Configure the stress test using STRESS_* environment variables"

    configure_stress_test
    report_configuration

    log "Delegating execution to load-test.sh"

    exec "${LOAD_TEST}"
}

main "$@"
