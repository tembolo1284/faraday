#!/usr/bin/env bash
set -Eeuo pipefail

# Idle snapshot recovery beyond UDP history, followed by live trading.
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=scripts/lib/compose.sh
source "${SCRIPT_DIR}/lib/compose.sh"
# shellcheck source=scripts/lib/assertions.sh
source "${SCRIPT_DIR}/lib/assertions.sh"
# shellcheck source=scripts/lib/workload.sh
source "${SCRIPT_DIR}/lib/workload.sh"

# Require stable producer statistics on three consecutive observations.
# In the historical phase Maxwell must be absent; in the live phases
# its cursor must reconcile with the snapshot and subsequent events.
wait_checkpoint() {
    local phase="$1" orders="$2" checkpoint="$3" limit="$4"
    local deadline=$((SECONDS + limit))
    local published accepted resting sessions mirrored next events sync
    local previous='' stable=0
    while (( SECONDS < deadline )); do
        ensure_running planck
        if [[ "$phase" == historical ]]; then
            if container_running maxwell; then
                die 'Maxwell must remain offline'
            fi
        else
            ensure_running maxwell
        fi
        collect_logs
        published="$(planck_feed_stat messages)"
        accepted="$(planck_engine_stat accepted)"
        resting="$(planck_engine_stat resting)"
        sessions="$(planck_gateway_stat sessions)"
        mirrored="$(planck_stat recovery messages)"
        if [[ "$published" =~ ^[1-9][0-9]*$ && "$accepted" == "$orders" &&
              "$resting" == 0 && "$sessions" == 0 && "$mirrored" == "$published" ]]; then
            if [[ "$phase" != historical ]]; then
                next="$(maxwell_status_stat next_expected)"
                events="$(maxwell_status_stat events)"
                sync="$(maxwell_status_stat synchronized)"
                if [[ "$sync" != true || "$next" != "$((published + 1))" ||
                      "$events" != "$((published - checkpoint))" ||
                      "$(planck_stat recovery made)" != 1 ||
                      "$(maxwell_status_stat duplicates)" != 0 ]] ||
                   (( published < checkpoint )) ||
                   { [[ "$phase" == snapshot ]] && (( published != checkpoint )); } ||
                   { [[ "$phase" == resumed ]] && (( published <= checkpoint )); }; then
                    stable=0; previous=''; sleep 1; continue
                fi
            fi
            if [[ "$published" == "$previous" ]]; then
                stable=$((stable + 1))
            else
                stable=1
            fi
            previous="$published"
            log "$phase: accepted=$accepted published=$published stable=$stable"
            if (( stable >= 3 )); then
                CONVERGED_EVENTS="$published"
                return 0
            fi
        else
            stable=0; previous=''
        fi
        sleep 1
    done
    die "Convergence timed out: $phase"
}

assert_tcp_counters() {
    local key
    for key in refused rejected protocol_errors timeouts overruns streams_lost tee_dropped replays replayed; do
        assert_equal "TCP recovery $key" 0 "$(planck_stat recovery "$key")"
    done
    for key in connections snapshots made; do
        assert_equal "TCP recovery $key" 1 "$(planck_stat recovery "$key")"
    done
    assert_positive 'TCP response bytes' "$(planck_stat recovery bytes)"
    assert_equal 'Recovery mirror events' "$(planck_feed_stat messages)" "$(planck_stat recovery messages)"
    for key in retransmit_requests retransmitted refused; do
        assert_equal "UDP $key" 0 "$(planck_feed_stat "$key")"
    done
}

main() {
    init_test tcp-recovery
    COMPOSE=(docker compose -f compose.yaml -f compose.recovery.yaml)
    "${COMPOSE[@]}" config --quiet
    "${COMPOSE[@]}" config >"${ARTIFACT_DIR}/compose.resolved.yaml"
    COMPOSE_ENVIRONMENT="$("${COMPOSE[@]}" config --environment)"

    local historical_orders=100000 live_orders=21000 total_orders=121000
    local checkpoint total_events live_events historical_trades failures offline_failures key
    install_cleanup_traps
    claim_stack
    start_planck
    run_loadgen historical 100000 0 1 32 1000
    wait_checkpoint historical "$historical_orders" 0 "$CONVERGENCE_TIMEOUT"
    checkpoint="$CONVERGED_EVENTS"
    assert_at_least 'History exceeds UDP capacity' "$((HISTORY_CAPACITY + 1))" "$checkpoint"
    assert_at_least 'History exceeds Maxwell large-gap threshold' 100001 "$checkpoint"
    historical_trades="$(planck_engine_stat trades)"
    assert_positive 'Historical trades' "$historical_trades"
    offline_failures="$(planck_feed_stat send_failures)"
    require_nonnegative_integer 'Offline send failures' "$offline_failures"
    cp "$PLANCK_LOG" "$ARTIFACT_DIR/planck-before-recovery.log"

    start_maxwell
    wait_checkpoint snapshot "$historical_orders" "$checkpoint" "$RECOVERY_TIMEOUT"
    assert_tcp_counters
    assert_equal 'Snapshot live events' 0 "$(maxwell_status_stat events)"
    assert_equal 'Snapshot UDP requests' 0 "$(maxwell_status_stat retransmit_requests)"
    failures="$(planck_feed_stat send_failures)"
    require_nonnegative_integer 'Post-snapshot send failures' "$failures"
    cp "$PLANCK_LOG" "$ARTIFACT_DIR/planck-after-recovery.log"
    cp "$MAXWELL_LOG" "$ARTIFACT_DIR/maxwell-after-recovery.log"

    run_loadgen resumed 20000 1000 1 1 2000
    wait_checkpoint resumed "$total_orders" "$checkpoint" "$CONVERGENCE_TIMEOUT"
    total_events="$CONVERGED_EVENTS"
    live_events=$((total_events - checkpoint))
    assert_positive 'Post-recovery events' "$live_events"
    assert_equal 'No additional live send failures' "$failures" "$(planck_feed_stat send_failures)"
    cp "$PLANCK_LOG" "$ARTIFACT_DIR/planck-after-live.log"
    cp "$MAXWELL_LOG" "$ARTIFACT_DIR/maxwell-after-live.log"
    stop_trading_services

    assert_planck_integrity "$total_orders" "$total_events"
    assert_tcp_counters
    assert_equal 'Maxwell consumed events' "$live_events" "$(summary_value 'Events consumed')"
    assert_equal 'Maxwell next upstream sequence' "$((total_events + 1))" "$(summary_value 'Next upstream sequence')"
    assert_equal 'Maxwell publication watermark' "$live_events" "$(summary_value 'Publication watermark')"
    assert_equal 'Maxwell resynchronizations' 1 "$(summary_value 'Resynchronizations')"
    assert_equal 'Maxwell synchronized' true "$(summary_value 'Synchronized')"
    assert_equal 'Maxwell books consistent' true "$(summary_value 'Books consistent')"
    assert_equal 'Maxwell instruments' "$MARKET_SYMBOLS" "$(summary_value 'Instruments')"
    for key in 'Resting orders' 'Duplicate events' 'Buffered events' 'Blocked events' 'Rejected datagrams' 'Foreign datagrams' 'Retransmission requests'; do
        assert_equal "Maxwell $key" 0 "$(summary_value "$key")"
    done
    assert_at_least 'Trades continued after recovery' "$((historical_trades + 1))" "$(planck_engine_stat trades)"
    assert_clean_shutdown
    report_diagnostics
    {
        printf 'historical_orders=%s\nlive_orders=%s\ntotal_orders=%s\n' "$historical_orders" "$live_orders" "$total_orders"
        printf 'snapshot_checkpoint=%s\nlive_events=%s\ntotal_events=%s\n' "$checkpoint" "$live_events" "$total_events"
        printf 'offline_send_failures=%s\npost_snapshot_send_failures=%s\nfinal_send_failures=%s\n' "$offline_failures" "$failures" "$(planck_feed_stat send_failures)"
        printf 'next_upstream_sequence=%s\npublication_watermark=%s\n' "$(summary_value 'Next upstream sequence')" "$(summary_value 'Publication watermark')"
        printf 'snapshots=%s\nresynchronizations=%s\nresult=passed\n' "$(planck_stat recovery made)" "$(summary_value 'Resynchronizations')"
    } >"$ARTIFACT_DIR/results.env"
    log 'All TCP recovery assertions passed'
}
main "$@"
