#!/usr/bin/env bash

# ============================================================
# Faraday shared workload execution and convergence
# ============================================================

# Shared configuration is provided by lib/common.sh.
# shellcheck disable=SC2154

# ============================================================
# Workload configuration
# ============================================================

expected_order_count() {
    local orders="${1:-${LOADGEN_ORDERS}}"
    local warmup="${2:-${LOADGEN_WARMUP}}"
    local sessions="${3:-${LOADGEN_SESSIONS}}"

    require_positive_integer "Orders" "${orders}"
    require_nonnegative_integer "Warmup" "${warmup}"
    require_positive_integer "Sessions" "${sessions}"

    printf '%s\n' "$((orders + warmup))"
}

# ============================================================
# Load generator execution
# ============================================================

run_loadgen() {
    local phase="${1:-live}"
    local orders="${2:-${LOADGEN_ORDERS}}"
    local warmup="${3:-${LOADGEN_WARMUP}}"
    local sessions="${4:-${LOADGEN_SESSIONS}}"
    local window="${5:-${LOADGEN_WINDOW}}"
    local client_id="${6:-${LOADGEN_CLIENT_ID}}"

    local destination
    local expected
    local started
    local elapsed
    local rc=0

    [[ "${phase}" =~ ^[a-zA-Z0-9_-]+$ ]] ||
        die "Invalid workload phase: ${phase}"

    require_positive_integer "Orders" "${orders}"
    require_nonnegative_integer "Warmup" "${warmup}"
    require_positive_integer "Sessions" "${sessions}"
    require_positive_integer "Window" "${window}"
    require_positive_integer "Client ID" "${client_id}"

    (( STACK_OWNED == 1 )) ||
        die "Cannot execute workload without stack ownership"

    ensure_running planck

    destination="${ARTIFACT_DIR}/loadgen-${phase}.log"

    expected="$(
        expected_order_count \
            "${orders}" "${warmup}" "${sessions}"
    )"

    log "Starting workload: ${phase}"
    log "Total timed orders: ${orders}"
    log "Total warmup orders: ${warmup}"
    log "Sessions: ${sessions}"
    log "Window: ${window}"
    log "Client ID: ${client_id}"
    log "Expected accepted orders: ${expected}"

    started="${SECONDS}"

    LOADGEN_ORDERS="${orders}" \
    LOADGEN_WARMUP="${warmup}" \
    LOADGEN_SESSIONS="${sessions}" \
    LOADGEN_WINDOW="${window}" \
    LOADGEN_CLIENT_ID="${client_id}" \
        timeout --kill-after=10s "${LOADGEN_TIMEOUT}s" \
        "${COMPOSE[@]}" run \
            --rm \
            -T \
            --interactive=false \
            loadgen \
            </dev/null \
            >"${destination}" 2>&1 || rc=$?

    elapsed=$((SECONDS - started))

    cat "${destination}"

    if (( rc == 124 || rc == 137 )); then
        die "Workload ${phase} timed out or was killed"
    fi

    if (( rc != 0 )); then
        die "Workload ${phase} failed (exit=${rc})"
    fi

    log "Workload ${phase} completed in ${elapsed}s"

    # Preserve the latest workload at the conventional path.
    cp "${destination}" "${LOADGEN_LOG}"

    # Record the effective configuration for reproducibility.
    {
        printf 'phase=%s\n' "${phase}"
        printf 'orders=%s\n' "${orders}"
        printf 'warmup=%s\n' "${warmup}"
        printf 'sessions=%s\n' "${sessions}"
        printf 'window=%s\n' "${window}"
        printf 'client_id=%s\n' "${client_id}"
        printf 'expected_orders=%s\n' "${expected}"
        printf 'elapsed_seconds=%s\n' "${elapsed}"
    } >"${ARTIFACT_DIR}/workload-${phase}.env"
}

# ============================================================
# Producer convergence
# ============================================================

wait_for_producer() {
    local expected_orders="$1"
    local deadline=$((SECONDS + CONVERGENCE_TIMEOUT))

    local published
    local accepted
    local resting
    local sessions
    local previous=""
    local stable=0

    require_positive_integer \
        "Expected accepted orders" "${expected_orders}"

    log "Waiting for producer convergence"

    while (( SECONDS < deadline )); do
        ensure_running planck

        if container_running maxwell; then
            die "Maxwell must remain offline during producer convergence"
        fi

        collect_logs

        published="$(planck_feed_stat messages)"
        accepted="$(planck_engine_stat accepted)"
        resting="$(planck_engine_stat resting)"
        sessions="$(planck_gateway_stat sessions)"

        if [[ "${accepted}" =~ ^[0-9]+$ ]] &&
            (( accepted > expected_orders )); then
            die "Planck accepted more orders than expected"
        fi

        if [[ "${published}" =~ ^[1-9][0-9]*$ &&
              "${accepted}" == "${expected_orders}" &&
              "${resting}" == "0" &&
              "${sessions}" == "0" ]]; then

            if (( published > HISTORY_CAPACITY )); then
                die "Workload exceeds retransmission history capacity"
            fi

            if [[ "${published}" == "${previous}" ]]; then
                stable=$((stable + 1))
            else
                stable=1
            fi

            previous="${published}"

            log "Published=${published}, accepted=${accepted}, resting=${resting}"

            if (( stable >= 3 )); then
                # Consumed by subsequent test phases.
                # shellcheck disable=SC2034
                PRODUCER_EVENTS="${published}"

                printf '%s\n' "${published}" \
                    >"${ARTIFACT_DIR}/producer-events.txt"

                log "Producer converged at ${published} events"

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

# ============================================================
# Consumer convergence
# ============================================================

wait_for_consumer() {
    local expected_orders="$1"
    local expected_events="${2:-0}"
    local mode="${3:-live}"

    local timeout_seconds
    local deadline

    local published
    local accepted
    local resting
    local sessions
    local consumed
    local duplicates
    local unique_consumed
    local next
    local synchronized
    local refused

    local producer_requests
    local consumer_requests
    local retransmitted

    local previous=""
    local stable=0

    require_positive_integer \
        "Expected accepted orders" "${expected_orders}"

    require_nonnegative_integer \
        "Expected events" "${expected_events}"

    case "${mode}" in
        live)
            timeout_seconds="${CONVERGENCE_TIMEOUT}"
            ;;
        recovery)
            timeout_seconds="${RECOVERY_TIMEOUT}"
            ;;
        *)
            die "Invalid convergence mode: ${mode}"
            ;;
    esac

    deadline=$((SECONDS + timeout_seconds))

    log "Waiting for consumer convergence (${mode})"

    while (( SECONDS < deadline )); do
        ensure_running planck
        ensure_running maxwell

        collect_logs

        published="$(planck_feed_stat messages)"
        accepted="$(planck_engine_stat accepted)"
        resting="$(planck_engine_stat resting)"
        sessions="$(planck_gateway_stat sessions)"

        refused="$(planck_feed_stat refused)"

        consumed="$(maxwell_status_stat events)"
        duplicates="$(maxwell_status_stat duplicates)"
        next="$(maxwell_status_stat next_expected)"
        synchronized="$(maxwell_status_stat synchronized)"

        producer_requests="$(
            planck_feed_stat retransmit_requests
        )"

        consumer_requests="$(
            maxwell_status_stat retransmit_requests
        )"

        retransmitted="$(
            planck_feed_stat retransmitted
        )"

        # ----------------------------------------------------
        # Detect invalid states immediately
        # ----------------------------------------------------

        if [[ "${refused}" =~ ^[0-9]+$ ]] &&
            (( refused > 0 )); then
            die "Planck refused retransmission requests"
        fi

        if [[ "${accepted}" =~ ^[0-9]+$ ]] &&
            (( accepted > expected_orders )); then
            die "Planck accepted more orders than expected"
        fi

        if (( expected_events > 0 )) &&
            [[ "${published}" =~ ^[0-9]+$ ]] &&
            (( published > expected_events )); then
            die "Published events exceeded expected total"
        fi

        # ----------------------------------------------------
        # Wait until all required counters are available
        # ----------------------------------------------------

        if [[ ! "${published}" =~ ^[1-9][0-9]*$ ||
              ! "${consumed}" =~ ^[0-9]+$ ||
              ! "${duplicates}" =~ ^[0-9]+$ ||
              ! "${next}" =~ ^[0-9]+$ ]]; then

            stable=0
            previous=""

            sleep 1
            continue
        fi

        (( duplicates <= consumed )) ||
            die "Maxwell duplicate count exceeds consumed events"

        unique_consumed=$((consumed - duplicates))

        log "Published=${published}, raw_consumed=${consumed}, duplicates=${duplicates}, unique_consumed=${unique_consumed}, synchronized=${synchronized}"

        # ----------------------------------------------------
        # Common convergence conditions
        # ----------------------------------------------------

        if [[ "${accepted}" != "${expected_orders}" ||
              "${resting}" != "0" ||
              "${sessions}" != "0" ||
              "${unique_consumed}" != "${published}" ||
              "${synchronized}" != "true" ]] ||
            (( next != published + 1 )); then

            stable=0
            previous=""

            sleep 1
            continue
        fi

        # A nonzero expected event count is an exact target.
        # Zero means discover the final count dynamically.

        if (( expected_events > 0 &&
              published != expected_events )); then

            stable=0
            previous=""

            sleep 1
            continue
        fi

        # ----------------------------------------------------
        # Recovery-specific convergence conditions
        # ----------------------------------------------------

        if [[ "${mode}" == "recovery" ]]; then
            if [[ ! "${producer_requests}" =~ ^[1-9][0-9]*$ ||
                  ! "${consumer_requests}" =~ ^[1-9][0-9]*$ ||
                  ! "${retransmitted}" =~ ^[1-9][0-9]*$ ]]; then

                stable=0
                previous=""

                sleep 1
                continue
            fi
        fi

        # ----------------------------------------------------
        # Require three stable observations
        # ----------------------------------------------------

        if [[ "${published}" == "${previous}" ]]; then
            stable=$((stable + 1))
        else
            stable=1
        fi

        previous="${published}"

        if (( stable >= 3 )); then
            # Shared result consumed by the test entry point.
            # shellcheck disable=SC2034
            CONVERGED_EVENTS="${published}"

            printf '%s\n' "${published}" \
                >"${ARTIFACT_DIR}/converged-events.txt"

            log "Consumer converged at ${published} events"

            return 0
        fi

        sleep 1
    done

    die "Consumer convergence timed out (${mode})"
}

