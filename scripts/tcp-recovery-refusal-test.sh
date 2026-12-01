#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2154
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

source "${SCRIPT_DIR}/lib/common.sh"
source "${SCRIPT_DIR}/lib/compose.sh"
source "${SCRIPT_DIR}/lib/assertions.sh"
source "${SCRIPT_DIR}/lib/workload.sh"

configure_stack() {
    COMPOSE=(docker compose -f compose.yaml -f compose.recovery.yaml)

    "${COMPOSE[@]}" config --quiet
    "${COMPOSE[@]}" config >"${ARTIFACT_DIR}/compose.resolved.yaml"
}

wait_producer() {
    local expected="$1"
    local deadline=$((SECONDS + CONVERGENCE_TIMEOUT))
    local published previous='' stable=0

    while (( SECONDS < deadline )); do
        ensure_running planck
        collect_service_log planck "$PLANCK_LOG"

        published="$(planck_feed_stat messages)"

        if [[ "$published" =~ ^[1-9][0-9]*$ &&
              "$(planck_engine_stat accepted)" == "$expected" &&
              "$(planck_engine_stat resting)" == 0 &&
              "$(planck_gateway_stat sessions)" == 0 &&
              "$(planck_stat recovery messages)" == "$published" ]]; then

            if [[ "$published" == "$previous" ]]; then
                stable=$((stable + 1))
            else
                stable=1
            fi

            previous="$published"

            if (( stable >= 3 )); then
                PRODUCED="$published"
                return 0
            fi
        else
            stable=0
            previous=''
        fi

        sleep 1
    done

    die 'Producer convergence timed out'
}

assert_producer() {
    local orders="$1" events="$2" key

    assert_equal 'Accepted orders' "$orders" \
        "$(planck_engine_stat accepted)"

    assert_equal 'Published events' "$events" \
        "$(planck_feed_stat messages)"

    assert_equal 'Recovery mirror events' "$events" \
        "$(planck_stat recovery messages)"

    assert_positive 'Trades' "$(planck_engine_stat trades)"

    for key in resting stalls; do
        assert_equal "Engine $key" 0 \
            "$(planck_engine_stat "$key")"
    done

    for key in sessions protocol_errors unsent; do
        assert_equal "Gateway $key" 0 \
            "$(planck_gateway_stat "$key")"
    done

    assert_equal 'Planck exit code' 0 \
        "$(container_exit_code planck)"
}

assert_recovery_clean() {
    local key

    for key in refused rejected protocol_errors timeouts \
        overruns streams_lost tee_dropped; do

        assert_equal "TCP $key" 0 \
            "$(planck_stat recovery "$key")"
    done
}

main() {
    init_test tcp-recovery-refusal

    configure_stack

    install_cleanup_traps
    claim_stack

    start_planck

    # ========================================================
    # Phase 1: create a gap beyond Planck's UDP history but
    # within Maxwell's UDP recovery policy.
    # ========================================================

    run_loadgen historical 45000 0 1 32 1000

    wait_producer 45000

    local checkpoint="$PRODUCED"
    local deadline stable=0 key

    assert_at_least 'Beyond UDP retention' \
        "$((HISTORY_CAPACITY + 1))" "$checkpoint"

    assert_at_most 'Within UDP gap policy' \
        100000 "$checkpoint"

    # ========================================================
    # Phase 2: trigger UDP recovery and TCP fallback.
    # ========================================================

    start_maxwell

    deadline=$((SECONDS + RECOVERY_TIMEOUT))

    while (( SECONDS < deadline )); do
        ensure_running planck
        ensure_running maxwell

        collect_logs

        if [[ "$(maxwell_status_stat synchronized)" == true &&
              "$(maxwell_status_stat next_expected)" == "$((checkpoint + 1))" &&
              "$(planck_stat recovery made)" == 1 ]]; then

            stable=$((stable + 1))

            (( stable >= 3 )) && break
        else
            stable=0
        fi

        sleep 1
    done

    assert_at_least 'Stable recovery observations' 3 "$stable"

    # ========================================================
    # Phase 3: stop applications and validate recovery.
    # ========================================================

    stop_trading_services

    assert_producer 45000 "$checkpoint"

    assert_recovery_clean

    assert_positive 'UDP requests' \
        "$(planck_feed_stat retransmit_requests)"

    assert_positive 'UDP refusals' \
        "$(planck_feed_stat refused)"

    assert_equal 'UDP replayed events' 0 \
        "$(planck_feed_stat retransmitted)"

    assert_equal 'TCP snapshots made' 1 \
        "$(planck_stat recovery made)"

    assert_equal 'TCP replays' 0 \
        "$(planck_stat recovery replays)"

    assert_equal 'Next upstream sequence' \
        "$((checkpoint + 1))" \
        "$(summary_value 'Next upstream sequence')"

    assert_equal 'Maxwell synchronized' true \
        "$(summary_value 'Synchronized')"

    assert_equal 'Books consistent' true \
        "$(summary_value 'Books consistent')"

    assert_equal 'Resynchronizations' 1 \
        "$(summary_value 'Resynchronizations')"

    assert_equal 'Instruments' "$MARKET_SYMBOLS" \
        "$(summary_value 'Instruments')"

    assert_positive 'Maxwell UDP requests' \
        "$(summary_value 'Retransmission requests')"

    for key in \
        'Events consumed' \
        'Publication watermark' \
        'Resting orders' \
        'Duplicate events' \
        'Blocked events' \
        'Rejected datagrams' \
        'Foreign datagrams'; do

        assert_equal "Maxwell $key" 0 \
            "$(summary_value "$key")"
    done

    assert_clean_shutdown

    # ========================================================
    # Phase 4: preserve machine-readable results.
    # ========================================================

    printf 'checkpoint=%s\nudp_refusals=%s\nsnapshots=1\nresult=passed\n' \
        "$checkpoint" \
        "$(planck_feed_stat refused)" \
        >"$ARTIFACT_DIR/results.env"
}

main "$@"
