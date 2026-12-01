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
    init_test tcp-recovery-concurrent

    configure_stack

    install_cleanup_traps
    claim_stack

    start_planck

    # ========================================================
    # Phase 1: exhaust the UDP retransmission history.
    # ========================================================

    run_loadgen historical 100000 0 1 32 1000

    wait_producer 100000

    local checkpoint="$PRODUCED"
    local deadline pid accepted published overlap=0 key

    assert_at_least 'Oversized gap' 100001 "$checkpoint"

    # ========================================================
    # Phase 2: start a sustained concurrent trading workload.
    #
    # A slow closed-loop workload creates a sustained overlap
    # window in which Maxwell can perform snapshot recovery.
    # ========================================================

    (
        trap - EXIT INT TERM

        run_loadgen concurrent 100000 0 1 1 2000
    ) &

    pid=$!

    deadline=$((SECONDS + STARTUP_TIMEOUT))

    while (( SECONDS < deadline )); do
        ensure_running planck

        kill -0 "$pid" ||
            die 'Concurrent workload ended before Maxwell startup'

        collect_service_log planck "$PLANCK_LOG"

        accepted="$(planck_engine_stat accepted)"

        if [[ "$accepted" =~ ^[0-9]+$ ]] &&
           (( accepted > 100000 && accepted < 200000 )); then

            break
        fi

        sleep 1
    done


    if [[ ! "$accepted" =~ ^[0-9]+$ ]] ||
       (( accepted <= 100000 || accepted >= 200000 )); then
        die 'No active workload observed'
    fi

    # ========================================================
    # Phase 3: start Maxwell while Planck is actively trading.
    # ========================================================

    start_maxwell

    deadline=$((SECONDS + RECOVERY_TIMEOUT))

    while (( SECONDS < deadline )); do
        ensure_running planck
        ensure_running maxwell

        collect_logs

        accepted="$(planck_engine_stat accepted)"
        published="$(planck_feed_stat messages)"

        if [[ "$accepted" =~ ^[0-9]+$ &&
              "$published" =~ ^[0-9]+$ ]] &&
           (( accepted < 200000 && published > checkpoint )) &&
           [[ "$(planck_stat recovery made)" == 1 &&
              "$(maxwell_status_stat synchronized)" == true ]]; then

            overlap=1

            cp "$PLANCK_LOG" \
                "$ARTIFACT_DIR/planck-overlap.log"

            cp "$MAXWELL_LOG" \
                "$ARTIFACT_DIR/maxwell-overlap.log"

            break
        fi

        kill -0 "$pid" || break

        sleep 1
    done

    wait "$pid" ||
        die 'Concurrent workload failed'

    assert_equal \
        'Observed synchronization during active workload' \
        1 "$overlap"

    # ========================================================
    # Phase 4: wait for final producer and consumer convergence.
    # ========================================================

    wait_producer 200000

    local total="$PRODUCED"
    local stable=0

    deadline=$((SECONDS + CONVERGENCE_TIMEOUT))

    while (( SECONDS < deadline )); do
        ensure_running maxwell

        collect_logs

        if [[ "$(maxwell_status_stat synchronized)" == true &&
              "$(maxwell_status_stat next_expected)" == "$((total + 1))" ]]; then

            stable=$((stable + 1))

            (( stable >= 3 )) && break
        else
            stable=0
        fi

        sleep 1
    done

    assert_at_least 'Stable final convergence' 3 "$stable"

    # ========================================================
    # Phase 5: graceful shutdown and integrity validation.
    # ========================================================

    stop_trading_services

    assert_producer 200000 "$total"

    assert_recovery_clean

    assert_equal 'TCP snapshots made' 1 \
        "$(planck_stat recovery made)"

    assert_equal 'Final upstream cursor' \
        "$((total + 1))" \
        "$(summary_value 'Next upstream sequence')"

    assert_equal 'Synchronized' true \
        "$(summary_value 'Synchronized')"

    assert_equal 'Books consistent' true \
        "$(summary_value 'Books consistent')"

    assert_equal 'Instruments' "$MARKET_SYMBOLS" \
        "$(summary_value 'Instruments')"

    assert_positive 'Post-recovery publications' \
        "$(summary_value 'Publication watermark')"

    for key in \
        'Resting orders' \
        'Blocked events' \
        'Rejected datagrams' \
        'Foreign datagrams'; do

        assert_equal "Maxwell $key" 0 \
            "$(summary_value "$key")"
    done

    assert_clean_shutdown

    # ========================================================
    # Phase 6: record actual TCP replay coverage.
    # ========================================================

    local replays replayed

    replays="$(planck_stat recovery replays)"
    replayed="$(planck_stat recovery replayed)"

    printf 'historical_checkpoint=%s\nfinal_events=%s\noverlap_observed=1\ntcp_replays=%s\ntcp_replayed_events=%s\nresult=passed\n' \
        "$checkpoint" \
        "$total" \
        "$replays" \
        "$replayed" \
        >"$ARTIFACT_DIR/results.env"

    if [[ "$replayed" == 0 ]]; then
        log 'TCP replay not exercised: concurrent snapshot coverage only'
    fi
}

main "$@"
