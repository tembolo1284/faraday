#!/usr/bin/env bash
#
# Faraday long-running endurance test.
#
# Default workload:
#   100,000,000 timed orders
#       100,000 warmup orders
#             4 sessions
#            32 outstanding-order window
#
# Usage:
#   ./scripts/endurance-test.sh
#
# Optional configuration:
#   ENDURANCE_ORDERS=100000000
#   ENDURANCE_WARMUP=100000
#   ENDURANCE_SESSIONS=4
#   ENDURANCE_WINDOW=32
#   ENDURANCE_TIMEOUT=3600
#   ENDURANCE_CONVERGENCE_TIMEOUT=180
#   ENDURANCE_MONITOR_INTERVAL=2

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

LOAD_TEST="${SCRIPT_DIR}/load-test.sh"
readonly LOAD_TEST

log() {
    printf '[faraday:endurance] %s\n' "$*"
}

die() {
    log "ERROR: $*" >&2
    exit 1
}

configure_endurance_test() {
    export TEST_ORDERS="${ENDURANCE_ORDERS:-100000000}"
    export TEST_WARMUP="${ENDURANCE_WARMUP:-100000}"
    export TEST_SESSIONS="${ENDURANCE_SESSIONS:-4}"
    export TEST_WINDOW="${ENDURANCE_WINDOW:-32}"
    export TEST_TIMEOUT="${ENDURANCE_TIMEOUT:-3600}"
    export TEST_CONVERGENCE_TIMEOUT="${ENDURANCE_CONVERGENCE_TIMEOUT:-180}"
    export TEST_MONITOR_INTERVAL="${ENDURANCE_MONITOR_INTERVAL:-2}"
}

report_configuration() {
    log "=================================================="
    log "Faraday endurance test"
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
        die "Configure the endurance test using ENDURANCE_* environment variables"

    configure_endurance_test
    report_configuration

    log "Delegating execution to load-test.sh"

    exec "${LOAD_TEST}"
}

main "$@"
