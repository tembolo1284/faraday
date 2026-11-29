#!/usr/bin/env bash
# Late-join recovery at and beyond Planck's retained history.
# shellcheck disable=SC1091,SC2154
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
source "${SCRIPT_DIR}/lib/common.sh"
source "${SCRIPT_DIR}/lib/compose.sh"
source "${SCRIPT_DIR}/lib/assertions.sh"
source "${SCRIPT_DIR}/lib/workload.sh"

configure_history() {
    HISTORY_PROFILE="${HISTORY_PROFILE:-within}"
    # Defaults verified against the current application sources.
    RETENTION=65536
    MAX_GAP=100000
    case "${HISTORY_PROFILE}" in
        within) DEFAULT_ORDERS=18000; MIN_EVENTS=1; MAX_EVENTS=60000 ;;
        near) DEFAULT_ORDERS=36000; MIN_EVENTS=63000; MAX_EVENTS=${RETENTION} ;;
        overflow) DEFAULT_ORDERS=45000; MIN_EVENTS=$((RETENTION + 1)); MAX_EVENTS=${MAX_GAP} ;;
        large-gap) DEFAULT_ORDERS=100000; MIN_EVENTS=$((MAX_GAP + 1)); MAX_EVENTS=0 ;;
        *) die "Unknown history profile: ${HISTORY_PROFILE}" ;;
    esac
    HISTORY_ORDERS="${HISTORY_ORDERS:-${DEFAULT_ORDERS}}"
    HISTORY_WARMUP="${HISTORY_WARMUP:-0}"
    export LOADGEN_TIMEOUT_SECONDS="${HISTORY_LOADGEN_TIMEOUT:-300}"
    export CONVERGENCE_TIMEOUT_SECONDS="${HISTORY_CONVERGENCE_TIMEOUT:-60}"
    export RECOVERY_TIMEOUT_SECONDS="${HISTORY_RECOVERY_TIMEOUT:-180}"
    require_positive_integer "History orders" "${HISTORY_ORDERS}"
    require_nonnegative_integer "History warmup" "${HISTORY_WARMUP}"
}

# Unlike wait_for_producer, this deliberately permits history overflow.
wait_for_history_workload() {
    local deadline=$((SECONDS + CONVERGENCE_TIMEOUT))
    local published accepted resting sessions previous="" stable=0
    while (( SECONDS < deadline )); do
        ensure_running planck
        if container_running maxwell; then
            die "Maxwell must remain offline"
        fi
        collect_service_log planck "${PLANCK_LOG}"
        published="$(planck_feed_stat messages)"
        accepted="$(planck_engine_stat accepted)"
        resting="$(planck_engine_stat resting)"
        sessions="$(planck_gateway_stat sessions)"
        if [[ "${published}" =~ ^[1-9][0-9]*$ &&
              "${accepted}" == "${EXPECTED_ORDERS}" &&
              "${resting}" == 0 && "${sessions}" == 0 ]]; then
            if [[ "${published}" == "${previous}" ]]; then
                stable=$((stable + 1))
            else
                stable=1
            fi
            previous="${published}"
            log "Producer events=${published}, stable=${stable}/3"
            if (( stable >= 3 )); then
                PRODUCED_EVENTS="${published}"
                return 0
            fi
        else
            stable=0
            previous=""
        fi
        sleep 1
    done
    die "Producer convergence timed out"
}

validate_event_range() {
    assert_at_least "Generated event count" "${MIN_EVENTS}" "${PRODUCED_EVENTS}"
    if (( MAX_EVENTS > 0 )); then
        assert_at_most "Generated event count" "${MAX_EVENTS}" "${PRODUCED_EVENTS}"
    fi
    OLDEST_SEQUENCE=1
    if (( PRODUCED_EVENTS > RETENTION )); then
        OLDEST_SEQUENCE=$((PRODUCED_EVENTS - RETENTION + 1))
    fi
    log "Produced=${PRODUCED_EVENTS}, oldest retained=${OLDEST_SEQUENCE}"
}

validate_producer() {
    assert_equal "Planck accepted orders" "${EXPECTED_ORDERS}" "$(planck_engine_stat accepted)"
    assert_equal "Planck published events" "${PRODUCED_EVENTS}" "$(planck_feed_stat messages)"
    assert_positive "Planck trades" "$(planck_engine_stat trades)"
    assert_equal "Planck resting orders" 0 "$(planck_engine_stat resting)"
    assert_equal "Planck stalls" 0 "$(planck_engine_stat stalls)"
    assert_equal "Gateway sessions" 0 "$(planck_gateway_stat sessions)"
    assert_equal "Gateway protocol errors" 0 "$(planck_gateway_stat protocol_errors)"
    assert_equal "Gateway unsent reports" 0 "$(planck_gateway_stat unsent)"
    assert_equal "Planck exit code" 0 "$(container_exit_code planck)"
}

recover_history() {
    start_maxwell
    wait_for_consumer "${EXPECTED_ORDERS}" "${PRODUCED_EVENTS}" recovery
    stop_trading_services
    validate_producer
    assert_maxwell_integrity "${PRODUCED_EVENTS}" 0 1
    assert_recovery_activity
    assert_equal "Maxwell duplicate events" 0 "$(summary_value 'Duplicate events')"
    assert_clean_shutdown
    OUTCOME=recovered
}

expect_recovery_failure() {
    local deadline=$((SECONDS + RECOVERY_TIMEOUT))
    local id state next sync
    # Do not use start_maxwell: expected failure can precede readiness polling.
    start_service maxwell
    id="$(container_id maxwell)"
    [[ -n "${id}" ]] || die "Maxwell container missing"
    while (( SECONDS < deadline )); do
        ensure_running planck
        state="$(docker inspect --format '{{.State.Status}}' "${id}")"
        collect_service_log maxwell "${MAXWELL_LOG}"
        next="$(maxwell_status_stat next_expected)"
        sync="$(maxwell_status_stat synchronized)"
        if [[ "${next}" == "$((PRODUCED_EVENTS + 1))" && "${sync}" == true ]]; then
            die "Maxwell unexpectedly converged beyond retained history"
        fi
        if [[ "${state}" == exited ]]; then
            break
        fi
        [[ "${state}" == running ]] || die "Unexpected Maxwell state: ${state}"
        sleep 1
    done
    assert_equal "Maxwell terminal state" exited "${state:-unknown}"
    assert_equal "Maxwell expected failure exit code" 1 "$(container_exit_code maxwell)"
    grep -Fxq 'maxwell-server: required upstream recovery is unavailable' "${MAXWELL_LOG}" ||
        die "Maxwell did not report the expected recovery-unavailable error"
    if grep -q '^Stop reason:' "${MAXWELL_LOG}"; then
        die "Unexpected successful runtime summary"
    fi
    docker inspect "${id}" >"${ARTIFACT_DIR}/maxwell-inspect.json"
    stop_service planck
    collect_logs
    validate_producer
    if [[ "${HISTORY_PROFILE}" == overflow ]]; then
        assert_positive "Planck refused expired requests" "$(planck_feed_stat refused)"
        assert_positive "Planck received recovery requests" "$(planck_feed_stat retransmit_requests)"
    else
        assert_equal "Planck requests for oversized gap" 0 "$(planck_feed_stat retransmit_requests)"
        assert_equal "Planck refused requests" 0 "$(planck_feed_stat refused)"
    fi
    assert_equal "Planck retransmitted events" 0 "$(planck_feed_stat retransmitted)"
    OUTCOME=recovery-unavailable
}

write_results() {
    cat >"${ARTIFACT_DIR}/results.env" <<RESULTS
profile=${HISTORY_PROFILE}
history_capacity=${RETENTION}
max_recoverable_gap=${MAX_GAP}
expected_orders=${EXPECTED_ORDERS}
accepted_orders=$(planck_engine_stat accepted)
published_events=${PRODUCED_EVENTS}
oldest_retained_sequence=${OLDEST_SEQUENCE}
retransmission_requests=$(planck_feed_stat retransmit_requests)
retransmitted_events=$(planck_feed_stat retransmitted)
refused_requests=$(planck_feed_stat refused)
planck_exit_code=$(container_exit_code planck)
maxwell_exit_code=$(container_exit_code maxwell)
outcome=${OUTCOME}
result=passed
RESULTS
    cat "${ARTIFACT_DIR}/results.env"
}

main() {
    configure_history
    init_test history
    assert_equal "Configured history capacity" "${RETENTION}" "${HISTORY_CAPACITY}"
    EXPECTED_ORDERS="$(expected_order_count "${HISTORY_ORDERS}" "${HISTORY_WARMUP}" 1)"
    log "History profile: ${HISTORY_PROFILE}"
    install_cleanup_traps
    claim_stack
    start_planck
    run_loadgen historical "${HISTORY_ORDERS}" "${HISTORY_WARMUP}" 1 32 "${LOADGEN_CLIENT_ID}"
    wait_for_history_workload
    validate_event_range
    cp "${PLANCK_LOG}" "${ARTIFACT_DIR}/planck-before-recovery.log"
    case "${HISTORY_PROFILE}" in
        within|near) recover_history ;;
        overflow|large-gap) expect_recovery_failure ;;
    esac
    write_results
}

main "$@"

