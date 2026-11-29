#!/usr/bin/env bash

set -Eeuo pipefail

# ============================================================
# Faraday recovery-to-live resumption integration test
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

# ============================================================
# Configuration
# ============================================================

validate_configuration() {
    assert_equal "Recovery test sessions" \
        "1" "${LOADGEN_SESSIONS}"
}

# ============================================================
# Main test
# ============================================================

main() {
    init_test resumption

    validate_configuration

    local historical_orders
    local historical_events
    local historical_trades

    local recovery_producer_requests
    local recovery_consumer_requests
    local recovery_retransmitted
    local recovery_send_failures

    local live_client_id
    local total_orders
    local total_events
    local live_events
    local total_trades

    historical_orders="$(expected_order_count)"

    total_orders=$((historical_orders * 2))

    live_client_id=$((LOADGEN_CLIENT_ID + 1))

    install_cleanup_traps
    claim_stack

    log "Starting recovery-to-live resumption test"
    log "Historical orders: ${historical_orders}"
    log "Total expected orders: ${total_orders}"

    # --------------------------------------------------------
    # Phase 1: Start Planck without Maxwell
    # --------------------------------------------------------

    log "Phase 1: Starting producer"

    start_planck

    if container_running maxwell; then
        die "Maxwell must remain offline"
    fi

    # --------------------------------------------------------
    # Phase 2: Generate historical market data
    # --------------------------------------------------------

    log "Phase 2: Executing historical workload"

    run_loadgen historical

    wait_for_producer "${historical_orders}"

    historical_events="${PRODUCER_EVENTS}"

    historical_trades="$(planck_engine_stat trades)"

    assert_positive \
        "Historical trades" "${historical_trades}"

    assert_at_most \
        "Historical events within recovery capacity" \
        "${HISTORY_CAPACITY}" \
        "${historical_events}"

    cp "${PLANCK_LOG}" \
        "${ARTIFACT_DIR}/planck-before-recovery.log"

    log "Historical events: ${historical_events}"

    # --------------------------------------------------------
    # Phase 3: Recover Maxwell
    # --------------------------------------------------------

    log "Phase 3: Starting Maxwell and recovering history"

    start_maxwell

    wait_for_consumer \
        "${historical_orders}" \
        "${historical_events}" \
        recovery

    assert_equal "Recovered event count" \
        "${historical_events}" \
        "${CONVERGED_EVENTS}"

    recovery_producer_requests="$(
        planck_feed_stat retransmit_requests
    )"

    recovery_consumer_requests="$(
        maxwell_status_stat retransmit_requests
    )"

    recovery_retransmitted="$(
        planck_feed_stat retransmitted
    )"

    recovery_send_failures="$(
        planck_feed_stat send_failures
    )"

    assert_positive \
        "Recovery producer requests" \
        "${recovery_producer_requests}"

    assert_positive \
        "Recovery consumer requests" \
        "${recovery_consumer_requests}"

    assert_at_least \
        "Recovered retransmissions" \
        "${historical_events}" \
        "${recovery_retransmitted}"

    require_nonnegative_integer \
        "Recovery send failures" \
        "${recovery_send_failures}"

    cp "${PLANCK_LOG}" \
        "${ARTIFACT_DIR}/planck-after-recovery.log"

    cp "${MAXWELL_LOG}" \
        "${ARTIFACT_DIR}/maxwell-after-recovery.log"

    log "Historical recovery completed"

    # --------------------------------------------------------
    # Phase 4: Resume live trading
    # --------------------------------------------------------

    log "Phase 4: Executing live workload"

    ensure_running planck
    ensure_running maxwell

    run_loadgen \
        resumed \
        "${LOADGEN_ORDERS}" \
        "${LOADGEN_WARMUP}" \
        "${LOADGEN_SESSIONS}" \
        "${LOADGEN_WINDOW}" \
        "${live_client_id}"

    wait_for_consumer \
        "${total_orders}" \
        0 \
        live

    total_events="${CONVERGED_EVENTS}"

    live_events=$((total_events - historical_events))

    assert_positive \
        "New live events" "${live_events}"

    log "Historical events: ${historical_events}"
    log "New live events: ${live_events}"
    log "Total upstream events: ${total_events}"

    collect_container_stats \
        "${ARTIFACT_DIR}/resources.jsonl"

    # --------------------------------------------------------
    # Phase 5: Graceful shutdown
    # --------------------------------------------------------

    log "Phase 5: Stopping trading services"

    stop_trading_services

    # --------------------------------------------------------
    # Phase 6: Validate final integrity
    # --------------------------------------------------------

    log "Phase 6: Validating recovery-to-live integrity"

    assert_planck_integrity \
        "${total_orders}" \
        "${total_events}"

    assert_maxwell_integrity \
        "${total_events}" \
        "${live_events}" \
        1

    assert_recovery_activity

    # --------------------------------------------------------
    # Verify that live trading did not require further recovery
    # --------------------------------------------------------

    assert_equal \
        "No additional producer retransmission requests" \
        "${recovery_producer_requests}" \
        "$(planck_feed_stat retransmit_requests)"

    assert_equal \
        "No additional consumer retransmission requests" \
        "${recovery_consumer_requests}" \
        "$(summary_value "Retransmission requests")"

    assert_equal \
        "No additional retransmitted events" \
        "${recovery_retransmitted}" \
        "$(planck_feed_stat retransmitted)"

    assert_equal \
        "No additional feed send failures" \
        "${recovery_send_failures}" \
        "$(planck_feed_stat send_failures)"

    assert_equal \
        "Maxwell duplicate events" \
        "0" \
        "$(summary_value "Duplicate events")"

    total_trades="$(planck_engine_stat trades)"

    assert_at_least \
        "Trades continued after recovery" \
        "$((historical_trades + 1))" \
        "${total_trades}"

    assert_clean_shutdown

    report_diagnostics

    # --------------------------------------------------------
    # Machine-readable test results
    # --------------------------------------------------------

    {
        printf 'historical_orders=%s\n' \
            "${historical_orders}"

        printf 'live_orders=%s\n' \
            "${historical_orders}"

        printf 'total_orders=%s\n' \
            "${total_orders}"

        printf 'historical_events=%s\n' \
            "${historical_events}"

        printf 'live_events=%s\n' \
            "${live_events}"

        printf 'total_events=%s\n' \
            "${total_events}"

        printf 'historical_trades=%s\n' \
            "${historical_trades}"

        printf 'live_trades=%s\n' \
            "$((total_trades - historical_trades))"

        printf 'total_trades=%s\n' \
            "${total_trades}"

        printf 'publication_watermark=%s\n' \
            "$(summary_value "Publication watermark")"

        printf 'next_upstream_sequence=%s\n' \
            "$(summary_value "Next upstream sequence")"

        printf 'retransmission_requests=%s\n' \
            "$(summary_value "Retransmission requests")"

        printf 'resynchronizations=%s\n' \
            "$(summary_value "Resynchronizations")"

        printf 'synchronized=%s\n' \
            "$(summary_value "Synchronized")"

        printf 'books_consistent=%s\n' \
            "$(summary_value "Books consistent")"

        printf 'result=passed\n'

    } >"${ARTIFACT_DIR}/results.env"

    log "All resumption assertions passed"
}

main "$@"
