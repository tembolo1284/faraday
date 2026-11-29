#!/usr/bin/env bash
#
# Live market data fault injection and recovery test.
#
# Phases:
#   1. Establish a synchronized baseline.
#   2. Generate orders under network impairment.
#   3. Remove impairment and verify convergence.
#   4. Resume normal trading.
#   5. Validate final system integrity.
#
# shellcheck disable=SC1091

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

source "${SCRIPT_DIR}/lib/common.sh"
source "${SCRIPT_DIR}/lib/compose.sh"
source "${SCRIPT_DIR}/lib/assertions.sh"
source "${SCRIPT_DIR}/lib/workload.sh"
source "${SCRIPT_DIR}/lib/monitoring.sh"
source "${SCRIPT_DIR}/lib/faults.sh"

# ============================================================
# Configuration
# ============================================================

configure_fault_test() {
    FAULT_TEST_PROFILE="${FAULT_TEST_PROFILE:-moderate-loss}"

    FAULT_BASELINE_ORDERS="${FAULT_BASELINE_ORDERS:-20000}"
    FAULT_IMPAIRED_ORDERS="${FAULT_IMPAIRED_ORDERS:-10000}"
    FAULT_RESUMED_ORDERS="${FAULT_RESUMED_ORDERS:-20000}"

    FAULT_TEST_WARMUP="${FAULT_TEST_WARMUP:-1000}"
    FAULT_TEST_SESSIONS="${FAULT_TEST_SESSIONS:-1}"
    FAULT_TEST_WINDOW="${FAULT_TEST_WINDOW:-1}"

    export LOADGEN_TIMEOUT_SECONDS="${FAULT_TEST_TIMEOUT:-180}"
    export RECOVERY_TIMEOUT_SECONDS="${FAULT_RECOVERY_TIMEOUT:-120}"
    export CONVERGENCE_TIMEOUT_SECONDS="${FAULT_CONVERGENCE_TIMEOUT:-60}"

    require_positive_integer \
        "Baseline orders" "${FAULT_BASELINE_ORDERS}"

    require_positive_integer \
        "Impaired orders" "${FAULT_IMPAIRED_ORDERS}"

    require_positive_integer \
        "Resumed orders" "${FAULT_RESUMED_ORDERS}"

    require_nonnegative_integer \
        "Warmup orders" "${FAULT_TEST_WARMUP}"

    require_positive_integer \
        "Sessions" "${FAULT_TEST_SESSIONS}"

    require_positive_integer \
        "Window" "${FAULT_TEST_WINDOW}"

    ((FAULT_TEST_SESSIONS <= 64)) ||
        die "Load generator supports at most 64 sessions"

    fault_profile_arguments "${FAULT_TEST_PROFILE}"
}

# ============================================================
# Cleanup
# ============================================================

fault_test_cleanup() {
    local rc=$?

    trap - EXIT
    trap '' INT TERM

    set +e

    stop_monitoring

    if ! fault_cleanup; then
        log "WARNING: Fault cleanup failed"
        rc=1
    fi

    # Preserve the original test status for the shared
    # cleanup function.
    (exit "${rc}") || cleanup
    cleanup
}

install_fault_test_traps() {
    trap fault_test_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

# ============================================================
# Kernel fault statistics
# ============================================================

fault_kernel_counter() {
    local key="$1"

    awk -v key="${key}" '
        /^qdisc netem 30:/ {
            selected = 1
            next
        }

        selected && /^[[:space:]]*Sent / {
            if (key == "packets") {
                packets = $4
                value = packets
            } else if (key == "dropped") {
                for (i = 1; i < NF; ++i) {
                    if ($i == "(dropped") {
                        value = $(i + 1)
                        gsub(/[^0-9]/, "", value)
                        break
                    }
                }
            }

            selected = 0
        }

        END {
            if (value != "") {
                print value
            }
        }
    ' "${FAULT_STATS_LOG}"
}

fault_classifier_matches() {
    awk '
        /flowid 1:3/ {
            for (i = 1; i < NF; ++i) {
                if ($i == "success") {
                    value = $(i + 1)
                    gsub(/[^0-9]/, "", value)
                }
            }
        }

        END {
            if (value != "") {
                print value
            }
        }
    ' "${FAULT_STATS_LOG}"
}

# ============================================================
# Baseline phase
# ============================================================

run_baseline_phase() {
    log "================================================"
    log "PHASE 1: Establish synchronized baseline"
    log "================================================"

    run_loadgen \
        baseline \
        "${FAULT_BASELINE_ORDERS}" \
        "${FAULT_TEST_WARMUP}" \
        "${FAULT_TEST_SESSIONS}" \
        "${FAULT_TEST_WINDOW}" \
        "${LOADGEN_CLIENT_ID}"

    wait_for_consumer "${BASELINE_EXPECTED}"

    BASELINE_EVENTS="${CONVERGED_EVENTS}"

    assert_positive \
        "Baseline market data events" \
        "${BASELINE_EVENTS}"

    assert_equal \
        "Baseline synchronized" \
        "true" \
        "$(maxwell_status_stat synchronized)"

    assert_equal \
        "Baseline retransmission requests" \
        "0" \
        "$(maxwell_status_stat retransmit_requests)"

    assert_equal \
        "Baseline Planck retransmissions" \
        "0" \
        "$(planck_feed_stat retransmitted)"

    assert_equal \
        "Baseline duplicate events" \
        "0" \
        "$(maxwell_status_stat duplicates)"

    cp "${PLANCK_LOG}" \
        "${ARTIFACT_DIR}/planck-baseline.log"

    cp "${MAXWELL_LOG}" \
        "${ARTIFACT_DIR}/maxwell-baseline.log"

    log "Baseline established at ${BASELINE_EVENTS} events"
}

# ============================================================
# Impaired trading phase
# ============================================================

run_impaired_phase() {
    log "================================================"
    log "PHASE 2: Trading under network impairment"
    log "================================================"

    fault_initialize

    fault_apply "${FAULT_TEST_PROFILE}"

    run_loadgen \
        impaired \
        "${FAULT_IMPAIRED_ORDERS}" \
        "${FAULT_TEST_WARMUP}" \
        "${FAULT_TEST_SESSIONS}" \
        "${FAULT_TEST_WINDOW}" \
        "$((LOADGEN_CLIENT_ID + FAULT_TEST_SESSIONS))"

    # Preserve application state while the fault is
    # still installed.
    collect_logs

    cp "${PLANCK_LOG}" \
        "${ARTIFACT_DIR}/planck-impaired.log"

    cp "${MAXWELL_LOG}" \
        "${ARTIFACT_DIR}/maxwell-impaired.log"

    fault_collect_stats ||
        die "Unable to collect impairment statistics"

    log "Impaired workload completed"
}

# ============================================================
# Recovery phase
# ============================================================

run_recovery_phase() {
    log "================================================"
    log "PHASE 3: Remove impairment and recover"
    log "================================================"

    fault_clear ||
        die "Unable to remove network impairment"

    KERNEL_PACKETS="$(fault_kernel_counter packets)"
    KERNEL_DROPS="$(fault_kernel_counter dropped)"
    CLASSIFIER_MATCHES="$(fault_classifier_matches)"

    assert_positive \
        "Market data classifier matches" \
        "${CLASSIFIER_MATCHES}"

    require_nonnegative_integer \
        "Kernel packet count" "${KERNEL_PACKETS}"

    require_nonnegative_integer \
        "Kernel drop count" "${KERNEL_DROPS}"

    case "${FAULT_TEST_PROFILE}" in
        light-loss|moderate-loss|heavy-loss|combined|interruption)
            assert_positive \
                "Kernel packet drops" \
                "${KERNEL_DROPS}"

            wait_for_consumer \
                "${IMPAIRED_EXPECTED}" \
                0 \
                recovery
            ;;

        *)
            wait_for_consumer \
                "${IMPAIRED_EXPECTED}" \
                0 \
                live
            ;;
    esac

    RECOVERED_EVENTS="${CONVERGED_EVENTS}"

    assert_positive \
        "Events generated during impairment" \
        "$((RECOVERED_EVENTS - BASELINE_EVENTS))"

    RECOVERY_REQUESTS="$(
        maxwell_status_stat retransmit_requests
    )"

    RECOVERY_RETRANSMITTED="$(
        planck_feed_stat retransmitted
    )"

    RECOVERY_DUPLICATES="$(
        maxwell_status_stat duplicates
    )"

    if [[ "${FAULT_TEST_PROFILE}" == "duplication" ]]; then
        assert_positive \
            "Duplicate events observed by Maxwell" \
            "${RECOVERY_DUPLICATES}"
    fi

    cp "${PLANCK_LOG}" \
        "${ARTIFACT_DIR}/planck-recovered.log"

    cp "${MAXWELL_LOG}" \
        "${ARTIFACT_DIR}/maxwell-recovered.log"

    log "Recovery completed at ${RECOVERED_EVENTS} events"
    log "Kernel packets transmitted: ${KERNEL_PACKETS}"
    log "Kernel packets dropped: ${KERNEL_DROPS}"
    log "Classifier matches: ${CLASSIFIER_MATCHES}"
    log "Retransmission requests: ${RECOVERY_REQUESTS}"
    log "Retransmitted events: ${RECOVERY_RETRANSMITTED}"
    log "Duplicate events: ${RECOVERY_DUPLICATES}"
}

# ============================================================
# Resumed trading phase
# ============================================================

run_resumed_phase() {
    log "================================================"
    log "PHASE 4: Resume normal trading"
    log "================================================"

    run_loadgen \
        resumed \
        "${FAULT_RESUMED_ORDERS}" \
        "${FAULT_TEST_WARMUP}" \
        "${FAULT_TEST_SESSIONS}" \
        "${FAULT_TEST_WINDOW}" \
        "$((LOADGEN_CLIENT_ID + 2 * FAULT_TEST_SESSIONS))"

    wait_for_consumer "${TOTAL_EXPECTED}"

    TOTAL_EVENTS="${CONVERGED_EVENTS}"

    assert_positive \
        "Events generated after recovery" \
        "$((TOTAL_EVENTS - RECOVERED_EVENTS))"

    assert_equal \
        "No additional recovery requests after recovery" \
        "${RECOVERY_REQUESTS}" \
        "$(maxwell_status_stat retransmit_requests)"

    assert_equal \
        "No additional retransmissions after recovery" \
        "${RECOVERY_RETRANSMITTED}" \
        "$(planck_feed_stat retransmitted)"

    assert_equal \
        "No additional duplicates after recovery" \
        "${RECOVERY_DUPLICATES}" \
        "$(maxwell_status_stat duplicates)"

    log "Normal trading successfully resumed"
}

# ============================================================
# Final integrity assertions
# ============================================================

validate_fault_test() {
    log "================================================"
    log "PHASE 5: Final integrity validation"
    log "================================================"

    assert_planck_integrity \
        "${TOTAL_EXPECTED}" \
        "${TOTAL_EVENTS}"

    RAW_CONSUMED_EVENTS="$(summary_value "Events consumed")"
    DUPLICATE_EVENTS="$(summary_value "Duplicate events")"

    require_nonnegative_integer \
        "Maxwell raw consumed events" "${RAW_CONSUMED_EVENTS}"
    require_nonnegative_integer \
        "Maxwell duplicate events" "${DUPLICATE_EVENTS}"

    ((DUPLICATE_EVENTS <= RAW_CONSUMED_EVENTS)) ||
        die "Maxwell duplicate count exceeds consumed events"

    UNIQUE_CONSUMED_EVENTS=$((RAW_CONSUMED_EVENTS - DUPLICATE_EVENTS))

    log "Maxwell raw consumed events: ${RAW_CONSUMED_EVENTS}"
    log "Maxwell duplicate events: ${DUPLICATE_EVENTS}"
    log "Maxwell unique consumed events: ${UNIQUE_CONSUMED_EVENTS}"

    assert_equal \
        "Maxwell unique events consumed" \
        "${TOTAL_EVENTS}" \
        "${UNIQUE_CONSUMED_EVENTS}"

    assert_equal \
        "Maxwell final duplicate count" \
        "${RECOVERY_DUPLICATES}" \
        "${DUPLICATE_EVENTS}"

    assert_equal \
        "Maxwell next upstream sequence" \
        "$((TOTAL_EVENTS + 1))" \
        "$(summary_value "Next upstream sequence")"

    assert_equal \
        "Maxwell synchronized" \
        "true" \
        "$(summary_value "Synchronized")"

    assert_equal \
        "Maxwell books consistent" \
        "true" \
        "$(summary_value "Books consistent")"

    assert_equal \
        "Maxwell instruments" \
        "${MARKET_SYMBOLS}" \
        "$(summary_value "Instruments")"

    assert_equal \
        "Maxwell resting orders" \
        "0" \
        "$(summary_value "Resting orders")"

    # Buffered events is a cumulative counter recording
    # events buffered during sequence-gap recovery.
    #
    # It is not the current recovery buffer occupancy.
    # Nonzero values are legitimate during fault tests.
    #
    # Convergence is verified independently through the
    # unique consumed event count, next upstream sequence,
    # synchronization state and book consistency.
    local buffered_events

    buffered_events="$(summary_value "Buffered events")"

    require_nonnegative_integer \
        "Maxwell cumulative buffered events" \
        "${buffered_events}"

    log "Maxwell cumulative buffered events: ${buffered_events}"

    assert_equal \
        "Maxwell blocked events" \
        "0" \
        "$(summary_value "Blocked events")"

    assert_equal \
        "Maxwell rejected datagrams" \
        "0" \
        "$(summary_value "Rejected datagrams")"

    assert_equal \
        "Maxwell foreign datagrams" \
        "0" \
        "$(summary_value "Foreign datagrams")"

    assert_equal \
        "Planck refused retransmissions" \
        "0" \
        "$(planck_feed_stat refused)"

    # Recovery events are applied without necessarily being
    # published downstream. Therefore the upstream sequence
    # and publication watermark are not required to match.
    local watermark
    local resynchronizations

    watermark="$(summary_value "Publication watermark")"

    resynchronizations="$(
        summary_value "Resynchronizations"
    )"

    assert_at_least \
        "Publication watermark covers baseline and resumed events" \
        "$((BASELINE_EVENTS + TOTAL_EVENTS - RECOVERED_EVENTS))" \
        "${watermark}"

    assert_at_most \
        "Publication watermark within upstream event count" \
        "${TOTAL_EVENTS}" \
        "${watermark}"

    require_nonnegative_integer \
        "Resynchronizations" \
        "${resynchronizations}"

    case "${FAULT_TEST_PROFILE}" in
        light-loss|moderate-loss|heavy-loss|combined|interruption)
            assert_recovery_activity
            ;;
    esac

    assert_clean_shutdown

    report_diagnostics
}

# ============================================================
# Results
# ============================================================

write_fault_results() {
    cat >"${ARTIFACT_DIR}/results.env" <<EOF
profile=${FAULT_TEST_PROFILE}
sessions=${FAULT_TEST_SESSIONS}
window=${FAULT_TEST_WINDOW}
baseline_orders=${BASELINE_EXPECTED}
impaired_orders=$((IMPAIRED_EXPECTED - BASELINE_EXPECTED))
resumed_orders=$((TOTAL_EXPECTED - IMPAIRED_EXPECTED))
expected_orders=${TOTAL_EXPECTED}
accepted_orders=$(planck_engine_stat accepted)
executed_trades=$(planck_engine_stat trades)
baseline_events=${BASELINE_EVENTS}
impaired_events=$((RECOVERED_EVENTS - BASELINE_EVENTS))
resumed_events=$((TOTAL_EVENTS - RECOVERED_EVENTS))
published_events=${TOTAL_EVENTS}
consumed_events=${RAW_CONSUMED_EVENTS}
raw_consumed_events=${RAW_CONSUMED_EVENTS}
unique_consumed_events=${UNIQUE_CONSUMED_EVENTS}
publication_watermark=$(summary_value "Publication watermark")
next_upstream_sequence=$(summary_value "Next upstream sequence")
classifier_matches=${CLASSIFIER_MATCHES}
kernel_packets=${KERNEL_PACKETS}
kernel_drops=${KERNEL_DROPS}
retransmission_requests=$(summary_value "Retransmission requests")
retransmitted_events=$(planck_feed_stat retransmitted)
duplicate_events=${DUPLICATE_EVENTS}
cumulative_buffered_events=$(summary_value "Buffered events")
resynchronizations=$(summary_value "Resynchronizations")
feed_send_failures=$(planck_feed_stat send_failures)
synchronized=$(summary_value "Synchronized")
books_consistent=$(summary_value "Books consistent")
result=passed
EOF

    log "Fault test results"

    cat "${ARTIFACT_DIR}/results.env"
}

# ============================================================
# Main
# ============================================================

main() {
    configure_fault_test

    init_test fault

    BASELINE_EXPECTED="$(
        expected_order_count \
            "${FAULT_BASELINE_ORDERS}" \
            "${FAULT_TEST_WARMUP}" \
            "${FAULT_TEST_SESSIONS}"
    )"

    local impaired_orders
    local resumed_orders

    impaired_orders="$(
        expected_order_count \
            "${FAULT_IMPAIRED_ORDERS}" \
            "${FAULT_TEST_WARMUP}" \
            "${FAULT_TEST_SESSIONS}"
    )"

    resumed_orders="$(
        expected_order_count \
            "${FAULT_RESUMED_ORDERS}" \
            "${FAULT_TEST_WARMUP}" \
            "${FAULT_TEST_SESSIONS}"
    )"

    IMPAIRED_EXPECTED=$((BASELINE_EXPECTED + impaired_orders))
    TOTAL_EXPECTED=$((IMPAIRED_EXPECTED + resumed_orders))

    log "Fault profile: ${FAULT_TEST_PROFILE}"
    log "Baseline orders: ${BASELINE_EXPECTED}"
    log "Impaired orders: ${impaired_orders}"
    log "Resumed orders: ${resumed_orders}"
    log "Total expected orders: ${TOTAL_EXPECTED}"
    log "History capacity: ${HISTORY_CAPACITY}"

    install_fault_test_traps

    claim_stack

    start_live_stack

    start_monitoring "${TOTAL_EXPECTED}"

    run_baseline_phase

    run_impaired_phase

    run_recovery_phase

    run_resumed_phase

    stop_monitoring

    fault_cleanup ||
        die "Unable to finalize fault injection"

    stop_trading_services

    validate_fault_test

    write_fault_results
}

main "$@"

