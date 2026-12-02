#!/usr/bin/env bash
#
# Verify that recoverable UDP gaps do not invoke TCP recovery
# even when the TCP snapshot endpoint is configured.
#
# shellcheck disable=SC1091,SC2154
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

source "${SCRIPT_DIR}/lib/common.sh"
source "${SCRIPT_DIR}/lib/compose.sh"
source "${SCRIPT_DIR}/lib/assertions.sh"
source "${SCRIPT_DIR}/lib/workload.sh"

HISTORICAL_ORDERS=20000
HISTORICAL_WARMUP=1000
HISTORICAL_CLIENT_ID=1000

configure_stack() {
    COMPOSE=(
        docker compose
        -f "${ROOT_DIR}/compose.yaml"
        -f "${ROOT_DIR}/compose.recovery.yaml"
    )

    "${COMPOSE[@]}" config --quiet

    "${COMPOSE[@]}" config \
        >"${ARTIFACT_DIR}/compose.resolved.yaml"

    # Used indirectly by compose_env() in lib/common.sh.
    # shellcheck disable=SC2034
    COMPOSE_ENVIRONMENT="$(
        "${COMPOSE[@]}" config --environment
    )"
}

assert_tcp_unused() {
    local key

    for key in \
        open \
        connections \
        refused \
        snapshots \
        made \
        replays \
        replayed \
        rejected \
        protocol_errors \
        timeouts \
        overruns \
        bytes \
        streams_lost \
        tee_dropped; do

        assert_equal \
            "TCP recovery ${key}" \
            0 \
            "$(planck_stat recovery "${key}")"
    done
}

main() {
    init_test tcp-recovery-udp-preferred

    [[ -f compose.recovery.yaml ]] ||
        die 'Missing TCP recovery Compose overlay'

    configure_stack

    install_cleanup_traps
    claim_stack

    local expected_orders
    local expected_events
    local udp_requests
    local udp_retransmitted

    expected_orders=$(
        expected_order_count \
            "${HISTORICAL_ORDERS}" \
            "${HISTORICAL_WARMUP}" \
            1
    )

    # ========================================================
    # Phase 1: start Planck with TCP recovery enabled.
    # ========================================================

    start_planck

    # ========================================================
    # Phase 2: create a recoverable historical sequence gap.
    # ========================================================

    run_loadgen \
        historical \
        "${HISTORICAL_ORDERS}" \
        "${HISTORICAL_WARMUP}" \
        1 \
        1 \
        "${HISTORICAL_CLIENT_ID}"

    wait_for_producer "${expected_orders}"

    expected_events="${PRODUCER_EVENTS}"

    assert_positive \
        'Historical events' \
        "${expected_events}"

    assert_at_most \
        'Within UDP history capacity' \
        "${HISTORY_CAPACITY}" \
        "${expected_events}"

    assert_at_most \
        'Within Maxwell UDP gap policy' \
        100000 \
        "${expected_events}"

    assert_equal \
        'Recovery mirror events' \
        "${expected_events}" \
        "$(planck_stat recovery messages)"

    assert_tcp_unused

    cp "${PLANCK_LOG}" \
        "${ARTIFACT_DIR}/planck-before-recovery.log"

    # ========================================================
    # Phase 3: start Maxwell with both recovery paths enabled.
    # ========================================================

    start_maxwell

    wait_for_consumer \
        "${expected_orders}" \
        "${expected_events}" \
        recovery

    # ========================================================
    # Phase 4: gracefully stop both applications.
    # ========================================================

    stop_trading_services

    collect_logs

    # ========================================================
    # Phase 5: validate ordinary UDP recovery.
    # ========================================================

    assert_planck_integrity \
        "${expected_orders}" \
        "${expected_events}"

    assert_maxwell_integrity \
        "${expected_events}" \
        0 \
        1

    assert_recovery_activity

    assert_clean_shutdown

    udp_requests="$(
        planck_feed_stat retransmit_requests
    )"

    udp_retransmitted="$(
        planck_feed_stat retransmitted
    )"

    assert_positive \
        'UDP retransmission requests' \
        "${udp_requests}"

    assert_equal \
        'UDP retransmitted events' \
        "${expected_events}" \
        "${udp_retransmitted}"

    assert_equal \
        'UDP refused requests' \
        0 \
        "$(planck_feed_stat refused)"

    assert_equal \
        'Recovery mirror events' \
        "${expected_events}" \
        "$(planck_stat recovery messages)"

    # ========================================================
    # Phase 6: prove TCP recovery was never invoked.
    # ========================================================

    assert_tcp_unused

    # ========================================================
    # Phase 7: preserve machine-readable results.
    # ========================================================

    {
        printf 'accepted_orders=%s\n' \
            "${expected_orders}"

        printf 'historical_events=%s\n' \
            "${expected_events}"

        printf 'next_upstream_sequence=%s\n' \
            "$((expected_events + 1))"

        printf 'udp_requests=%s\n' \
            "${udp_requests}"

        printf 'udp_retransmitted_events=%s\n' \
            "${udp_retransmitted}"

        printf 'udp_refusals=0\n'
        printf 'tcp_connections=0\n'
        printf 'tcp_snapshots=0\n'
        printf 'tcp_replays=0\n'
        printf 'publication_watermark=0\n'
        printf 'resynchronizations=1\n'
        printf 'synchronized=true\n'
        printf 'books_consistent=true\n'
        printf 'result=passed\n'

    } >"${ARTIFACT_DIR}/results.env"

    report_diagnostics

    log 'UDP recovery succeeded without invoking TCP fallback'
}

main "$@"
