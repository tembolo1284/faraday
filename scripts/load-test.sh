#!/usr/bin/env bash

set -Eeuo pipefail

# ============================================================
# Faraday configurable sustained load test
# ============================================================

SCRIPT_DIR="$(
    cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &&
    pwd
)"

readonly SCRIPT_DIR

# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

# shellcheck source=scripts/lib/compose.sh
source "${SCRIPT_DIR}/lib/compose.sh"

# shellcheck source=scripts/lib/assertions.sh
source "${SCRIPT_DIR}/lib/assertions.sh"

# shellcheck source=scripts/lib/workload.sh
source "${SCRIPT_DIR}/lib/workload.sh"

# shellcheck source=scripts/lib/monitoring.sh
source "${SCRIPT_DIR}/lib/monitoring.sh"

# ============================================================
# Load test configuration
# ============================================================

configure_load_test() {
    export LOADGEN_ORDERS="${TEST_ORDERS:-1000000}"
    export LOADGEN_WARMUP="${TEST_WARMUP:-10000}"
    export LOADGEN_SESSIONS="${TEST_SESSIONS:-1}"
    export LOADGEN_WINDOW="${TEST_WINDOW:-1}"

    export LOADGEN_TIMEOUT_SECONDS="${TEST_TIMEOUT:-1800}"
    export CONVERGENCE_TIMEOUT_SECONDS="${TEST_CONVERGENCE_TIMEOUT:-120}"
}

validate_load_configuration() {
    assert_at_most \
        "Load generator sessions" \
        64 "${LOADGEN_SESSIONS}"

    assert_positive \
        "Timed orders" "${LOADGEN_ORDERS}"

    require_positive_integer \
        "Monitoring interval" \
        "${TEST_MONITOR_INTERVAL:-2}"
}

# ============================================================
# Resource observations
# ============================================================

sample_resources() {
    local phase="$1"

    log "Collecting resource statistics: ${phase}"

    collect_container_stats \
        "${ARTIFACT_DIR}/resources-${phase}.jsonl"
}

# ============================================================
# Machine-readable results
# ============================================================

write_results() {
    local expected_orders="$1"
    local total_events="$2"
    local elapsed="$3"

    {
        printf 'timed_orders=%s\n' "${LOADGEN_ORDERS}"
        printf 'warmup_orders=%s\n' "${LOADGEN_WARMUP}"
        printf 'sessions=%s\n' "${LOADGEN_SESSIONS}"
        printf 'window=%s\n' "${LOADGEN_WINDOW}"

        printf 'expected_orders=%s\n' "${expected_orders}"

        printf 'accepted_orders=%s\n' \
            "$(planck_engine_stat accepted)"

        printf 'executed_trades=%s\n' \
            "$(planck_engine_stat trades)"

        printf 'published_events=%s\n' "${total_events}"

        printf 'consumed_events=%s\n' \
            "$(summary_value "Events consumed")"

        printf 'publication_watermark=%s\n' \
            "$(summary_value "Publication watermark")"

        printf 'next_upstream_sequence=%s\n' \
            "$(summary_value "Next upstream sequence")"

        printf 'retransmission_requests=%s\n' \
            "$(summary_value "Retransmission requests")"

        printf 'resynchronizations=%s\n' \
            "$(summary_value "Resynchronizations")"

        printf 'duplicate_events=%s\n' \
            "$(summary_value "Duplicate events")"

        printf 'feed_send_failures=%s\n' \
            "$(planck_feed_stat send_failures)"

        printf 'engine_stalls=%s\n' \
            "$(planck_engine_stat stalls)"

        printf 'synchronized=%s\n' \
            "$(summary_value "Synchronized")"

        printf 'books_consistent=%s\n' \
            "$(summary_value "Books consistent")"

        printf 'elapsed_seconds=%s\n' "${elapsed}"

        printf 'monitor_interval_seconds=%s\n' \
            "${MONITOR_INTERVAL}"

        printf 'result=passed\n'

    } >"${ARTIFACT_DIR}/results.env"

    # Preserve the native benchmark output separately.
    awk '
        /^# .*orders timed in / ||
        /^# sent / ||
        /^benchmark \(ns\)/ ||
        /^order\.sent_to_answer/
    ' "${LOADGEN_LOG}" \
        >"${ARTIFACT_DIR}/benchmark.txt"
}

# ============================================================
# Monitoring diagnostics
# ============================================================

report_monitoring_results() {
    local samples=0
    local resource_samples=0
    local error_lines=0

    if [[ -f "${MONITOR_PROGRESS_FILE}" ]]; then
        samples="$(
            awk 'END { print (NR > 0 ? NR - 1 : 0) }' \
                "${MONITOR_PROGRESS_FILE}"
        )"
    fi

    if [[ -f "${MONITOR_RESOURCE_FILE}" ]]; then
        resource_samples="$(
            awk 'END { print NR + 0 }' \
                "${MONITOR_RESOURCE_FILE}"
        )"
    fi

    if [[ -f "${MONITOR_ERROR_FILE}" ]]; then
        error_lines="$(
            awk 'END { print NR + 0 }' \
                "${MONITOR_ERROR_FILE}"
        )"
    fi

    log "Monitoring progress samples: ${samples}"
    log "Monitoring resource records: ${resource_samples}"
    log "Monitoring diagnostic lines: ${error_lines}"

    if (( samples == 0 )); then
        log "WARNING: No workload progress samples collected"
    fi

    if (( resource_samples == 0 )); then
        log "WARNING: No continuous resource samples collected"
    fi

    if (( error_lines > 0 )); then
        log "WARNING: Monitoring diagnostics are available"
        log "See: ${MONITOR_ERROR_FILE}"
    fi

    log "Progress CSV: ${MONITOR_PROGRESS_FILE}"
    log "Resource JSONL: ${MONITOR_RESOURCE_FILE}"
}

# ============================================================
# Main test
# ============================================================

main() {
    configure_load_test

    init_test load

    validate_load_configuration

    local expected_orders
    local total_events
    local started
    local elapsed

    expected_orders="$(expected_order_count)"

    install_cleanup_traps
    claim_stack

    log "Starting sustained load test"
    log "Expected accepted orders: ${expected_orders}"

    # --------------------------------------------------------
    # Phase 1: Start services
    # --------------------------------------------------------

    log "Phase 1: Starting trading services"

    start_live_stack

    sample_resources before

    # --------------------------------------------------------
    # Phase 2: Execute monitored workload
    # --------------------------------------------------------

    log "Phase 2: Executing sustained workload"

    start_monitoring "${expected_orders}"

    started="${SECONDS}"

    run_loadgen sustained

    elapsed=$((SECONDS - started))

    # --------------------------------------------------------
    # Phase 3: Establish convergence
    # --------------------------------------------------------

    log "Phase 3: Waiting for market data convergence"

    wait_for_consumer "${expected_orders}"

    total_events="${CONVERGED_EVENTS}"

    # Keep monitoring active until market data has converged.
    stop_monitoring

    sample_resources after

    # --------------------------------------------------------
    # Phase 4: Graceful shutdown
    # --------------------------------------------------------

    log "Phase 4: Stopping trading services"

    stop_trading_services

    # --------------------------------------------------------
    # Phase 5: Validate correctness
    # --------------------------------------------------------

    log "Phase 5: Validating sustained workload integrity"

    assert_planck_integrity \
        "${expected_orders}" \
        "${total_events}"

    assert_maxwell_integrity \
        "${total_events}" \
        "${total_events}" \
        0

    assert_no_recovery_activity

    assert_clean_shutdown

    report_diagnostics

    report_monitoring_results

    # --------------------------------------------------------
    # Phase 6: Persist results
    # --------------------------------------------------------

    log "Phase 6: Writing benchmark results"

    write_results \
        "${expected_orders}" \
        "${total_events}" \
        "${elapsed}"

    log "Timed orders: ${LOADGEN_ORDERS}"
    log "Accepted orders: ${expected_orders}"
    log "Market data events: ${total_events}"
    log "Workload elapsed: ${elapsed}s"

    log "Native benchmark results:"

    cat "${ARTIFACT_DIR}/benchmark.txt"

    log "All sustained load assertions passed"
}

main "$@"
