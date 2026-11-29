#!/usr/bin/env bash

# ============================================================
# Faraday shared assertions and statistics extraction
# ============================================================

# Shared configuration is provided by lib/common.sh.
# shellcheck disable=SC2154

# ============================================================
# General assertions
# ============================================================

assert_equal() {
    local name="$1"
    local expected="$2"
    local actual="$3"

    if [[ "${expected}" != "${actual}" ]]; then
        die "${name}: expected '${expected}', got '${actual}'"
    fi

    log "PASS: ${name} = ${actual}"
}

assert_positive() {
    local name="$1"
    local actual="$2"

    [[ "${actual}" =~ ^[1-9][0-9]*$ ]] ||
        die "${name}: expected positive integer, got '${actual}'"

    log "PASS: ${name} = ${actual}"
}

assert_at_least() {
    local name="$1"
    local minimum="$2"
    local actual="$3"

    require_nonnegative_integer "${name} minimum" "${minimum}"
    require_nonnegative_integer "${name} actual" "${actual}"

    (( actual >= minimum )) ||
        die "${name}: expected >= ${minimum}, got ${actual}"

    log "PASS: ${name} = ${actual} (minimum ${minimum})"
}

assert_at_most() {
    local name="$1"
    local maximum="$2"
    local actual="$3"

    require_nonnegative_integer "${name} maximum" "${maximum}"
    require_nonnegative_integer "${name} actual" "${actual}"

    (( actual <= maximum )) ||
        die "${name}: expected <= ${maximum}, got ${actual}"

    log "PASS: ${name} = ${actual} (maximum ${maximum})"
}

# ============================================================
# Statistics extraction
# ============================================================

extract_field() {
    local line="$1"
    local key="$2"

    awk -v key="${key}" '
        {
            for (i = 1; i <= NF; ++i) {
                split($i, pair, "=")

                if (pair[1] == key) {
                    print pair[2]
                    exit
                }
            }
        }
    ' <<<"${line}"
}

latest_line() {
    local file="$1"
    local prefix="$2"

    [[ -f "${file}" ]] || return 1

    awk -v prefix="${prefix}" '
        index($0, prefix) == 1 {
            latest = $0
        }

        END {
            if (latest != "") {
                print latest
            }
        }
    ' "${file}"
}

# ============================================================
# Planck statistics
# ============================================================

planck_stat() {
    local category="$1"
    local key="$2"
    local line

    line="$(
        latest_line "${PLANCK_LOG}" "stats ${category} "
    )" || return 1

    extract_field "${line}" "${key}"
}

planck_engine_stat() {
    planck_stat engine "$1"
}

planck_gateway_stat() {
    planck_stat gateway "$1"
}

planck_feed_stat() {
    planck_stat feed "$1"
}

planck_latency_stat() {
    planck_stat latency "$1"
}

# ============================================================
# Maxwell statistics
# ============================================================

maxwell_status_stat() {
    local key="$1"
    local line

    line="$(
        latest_line "${MAXWELL_LOG}" "status "
    )" || return 1

    extract_field "${line}" "${key}"
}

summary_value() {
    local key="$1"

    [[ -f "${MAXWELL_LOG}" ]] || return 1

    awk -v prefix="${key}: " '
        index($0, prefix) == 1 {
            value = substr($0, length(prefix) + 1)
        }

        END {
            if (value != "") {
                print value
            }
        }
    ' "${MAXWELL_LOG}"
}

# ============================================================
# Planck correctness assertions
# ============================================================

assert_planck_integrity() {
    local expected_orders="$1"
    local expected_events="$2"

    log "Validating Planck integrity"

    assert_equal "Planck accepted orders" \
        "${expected_orders}" \
        "$(planck_engine_stat accepted)"

    assert_positive "Planck executed trades" \
        "$(planck_engine_stat trades)"

    assert_equal "Planck published events" \
        "${expected_events}" \
        "$(planck_feed_stat messages)"

    assert_equal "Planck resting orders" \
        "0" "$(planck_engine_stat resting)"

    assert_equal "Planck engine stalls" \
        "0" "$(planck_engine_stat stalls)"

    assert_equal "Gateway protocol errors" \
        "0" "$(planck_gateway_stat protocol_errors)"

    assert_equal "Gateway unsent reports" \
        "0" "$(planck_gateway_stat unsent)"

    assert_equal "Gateway active sessions" \
        "0" "$(planck_gateway_stat sessions)"

    assert_equal "Refused retransmission requests" \
        "0" "$(planck_feed_stat refused)"
}

# ============================================================
# Maxwell correctness assertions
# ============================================================

assert_maxwell_integrity() {
    local expected_events="$1"
    local expected_watermark="$2"
    local expected_resynchronizations="$3"

    require_positive_integer \
        "Expected events" "${expected_events}"

    require_nonnegative_integer \
        "Expected watermark" "${expected_watermark}"

    require_nonnegative_integer \
        "Expected resynchronizations" \
        "${expected_resynchronizations}"

    log "Validating Maxwell integrity"

    assert_equal "Maxwell consumed events" \
        "${expected_events}" \
        "$(summary_value "Events consumed")"

    assert_equal "Maxwell next upstream sequence" \
        "$((expected_events + 1))" \
        "$(summary_value "Next upstream sequence")"

    assert_equal "Maxwell publication watermark" \
        "${expected_watermark}" \
        "$(summary_value "Publication watermark")"

    assert_equal "Maxwell resynchronizations" \
        "${expected_resynchronizations}" \
        "$(summary_value "Resynchronizations")"

    assert_equal "Maxwell synchronization" \
        "true" "$(summary_value "Synchronized")"

    assert_equal "Maxwell book consistency" \
        "true" "$(summary_value "Books consistent")"

    assert_equal "Maxwell registered instruments" \
        "${MARKET_SYMBOLS}" \
        "$(summary_value "Instruments")"

    assert_equal "Maxwell resting orders" \
        "0" "$(summary_value "Resting orders")"

    assert_equal "Maxwell buffered events" \
        "0" "$(summary_value "Buffered events")"

    assert_equal "Maxwell blocked events" \
        "0" "$(summary_value "Blocked events")"

    assert_equal "Maxwell rejected datagrams" \
        "0" "$(summary_value "Rejected datagrams")"

    assert_equal "Maxwell foreign datagrams" \
        "0" "$(summary_value "Foreign datagrams")"
}

# ============================================================
# Recovery-specific assertions
# ============================================================

assert_recovery_activity() {
    log "Validating recovery activity"

    assert_positive "Maxwell retransmission requests" \
        "$(summary_value "Retransmission requests")"

    assert_positive "Planck received retransmission requests" \
        "$(planck_feed_stat retransmit_requests)"

    assert_positive "Planck retransmitted events" \
        "$(planck_feed_stat retransmitted)"

    assert_equal "Planck refused retransmission requests" \
        "0" "$(planck_feed_stat refused)"
}

assert_no_recovery_activity() {
    log "Validating uninterrupted live operation"

    assert_equal "Maxwell retransmission requests" \
        "0" "$(summary_value "Retransmission requests")"

    assert_equal "Planck received retransmission requests" \
        "0" "$(planck_feed_stat retransmit_requests)"

    assert_equal "Planck retransmitted events" \
        "0" "$(planck_feed_stat retransmitted)"

    assert_equal "Planck feed send failures" \
        "0" "$(planck_feed_stat send_failures)"

    assert_equal "Maxwell duplicate events" \
        "0" "$(summary_value "Duplicate events")"
}

# ============================================================
# Shutdown assertions
# ============================================================

assert_clean_shutdown() {
    log "Validating graceful shutdown"

    assert_equal "Maxwell stop reason" \
        "stop requested" "$(summary_value "Stop reason")"

    assert_equal "Planck exit code" \
        "0" "$(container_exit_code planck)"

    assert_equal "Maxwell exit code" \
        "0" "$(container_exit_code maxwell)"
}

# ============================================================
# Diagnostic reporting
# ============================================================

report_diagnostics() {
    log "Final diagnostic counters"

    log "Planck commands: $(planck_engine_stat commands)"
    log "Planck accepted: $(planck_engine_stat accepted)"
    log "Planck rejected: $(planck_engine_stat rejected)"
    log "Planck trades: $(planck_engine_stat trades)"
    log "Planck cancels: $(planck_engine_stat cancels)"
    log "Planck stalls: $(planck_engine_stat stalls)"

    log "Feed messages: $(planck_feed_stat messages)"
    log "Feed datagrams: $(planck_feed_stat datagrams)"
    log "Feed heartbeats: $(planck_feed_stat heartbeats)"
    log "Feed send failures: $(planck_feed_stat send_failures)"

    log "Feed retransmit requests: $(planck_feed_stat retransmit_requests)"
    log "Feed retransmitted events: $(planck_feed_stat retransmitted)"
    log "Feed refused requests: $(planck_feed_stat refused)"

    log "Maxwell consumed: $(summary_value "Events consumed")"
    log "Maxwell duplicates: $(summary_value "Duplicate events")"
    log "Maxwell buffered: $(summary_value "Buffered events")"
    log "Maxwell blocked: $(summary_value "Blocked events")"

    log "Maxwell watermark: $(summary_value "Publication watermark")"
    log "Maxwell resynchronizations: $(summary_value "Resynchronizations")"
}
