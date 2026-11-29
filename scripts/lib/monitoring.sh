#!/usr/bin/env bash
#
# Continuous workload and resource monitoring.
#
# Workload statistics and Docker resource statistics are collected
# independently to prevent resource sampling from delaying progress
# measurements.
#
# Shared configuration is provided by lib/common.sh.
# Container helpers are provided by lib/compose.sh.
# Statistics parsing is provided by lib/assertions.sh.
#
# shellcheck disable=SC2154

MONITOR_PID=""
MONITOR_RESOURCE_PID=""

MONITOR_INTERVAL=2
MONITOR_RESOURCE_INTERVAL=2

# ============================================================
# General helpers
# ============================================================

monitor_timestamp() {
    date -u '+%Y-%m-%dT%H:%M:%S.%NZ'
}

monitor_log() {
    printf '[faraday:monitor] %s\n' "$*"
}

monitor_error() {
    printf '%s %s\n' "$(monitor_timestamp)" "$*" >&2
}

monitor_counter() {
    local value="$1"

    if [[ "${value}" =~ ^[0-9]+$ ]]; then
        printf '%s\n' "${value}"
    else
        printf '0\n'
    fi
}

monitor_valid_counter() {
    [[ "$1" =~ ^(0|[1-9][0-9]*)$ ]]
}

# ============================================================
# Initialization
# ============================================================

monitor_initialize() {
    MONITOR_INTERVAL="${TEST_MONITOR_INTERVAL:-2}"

    MONITOR_RESOURCE_INTERVAL="${TEST_RESOURCE_INTERVAL:-${MONITOR_INTERVAL}}"

    require_positive_integer \
        "Monitoring interval" \
        "${MONITOR_INTERVAL}"

    require_positive_integer \
        "Resource monitoring interval" \
        "${MONITOR_RESOURCE_INTERVAL}"

    MONITOR_PROGRESS_FILE="${ARTIFACT_DIR}/progress.csv"
    MONITOR_RESOURCE_FILE="${ARTIFACT_DIR}/resources.jsonl"
    MONITOR_ERROR_FILE="${ARTIFACT_DIR}/monitoring-errors.log"

    local header

    header="timestamp,elapsed_seconds"
    header+=",accepted_orders,executed_trades"
    header+=",published_events,consumed_events"
    header+=",observed_lag,orders_per_second"
    header+=",events_per_second,progress_percent"
    header+=",eta_seconds,synchronized"
    header+=",sample_interval_seconds"
    header+=",planck_engine_timestamp"
    header+=",planck_feed_timestamp"
    header+=",maxwell_status_timestamp"
    header+=",planck_retransmission_requests"
    header+=",planck_retransmitted_events"
    header+=",planck_refused_requests"
    header+=",planck_send_failures"
    header+=",maxwell_retransmission_requests"
    header+=",maxwell_duplicate_events"
    header+=",unique_consumed_events"

    printf '%s\n' "${header}" >"${MONITOR_PROGRESS_FILE}"

    : >"${MONITOR_RESOURCE_FILE}"
    : >"${MONITOR_ERROR_FILE}"
}

# ============================================================
# Timestamped application log helpers
# ============================================================

monitor_latest_record() {
    local prefix="$1"

    awk -v prefix="${prefix}" '
        {
            timestamp = $1

            sub(/^[^[:space:]]+[[:space:]]+/, "")

            if (index($0, prefix) == 1) {
                record = timestamp "\t" $0
            }
        }

        END {
            if (record != "") {
                print record
            }
        }
    '
}

monitor_record_timestamp() {
    printf '%s\n' "${1%%$'\t'*}"
}

monitor_record_message() {
    printf '%s\n' "${1#*$'\t'}"
}

monitor_collect_logs() {
    local service="$1"
    local since="$2"

    timeout 5s "${COMPOSE[@]}" logs \
        --no-color \
        --no-log-prefix \
        --timestamps \
        --since "${since}" \
        "${service}"
}

# ============================================================
# Docker resource monitoring
# ============================================================

monitor_collect_resources() {
    local timestamp
    local containers
    local output
    local output_line

    local -a ids=()

    # Discover running containers in this Compose project.
    # This includes temporary load generator containers.
    if ! containers="$(
        timeout 5s docker ps \
            --filter \
            "label=com.docker.compose.project=${MONITOR_PROJECT}" \
            --format '{{.ID}} {{.Label "com.docker.compose.service"}}'
    )"; then
        return 1
    fi

    local id
    local service

    while read -r id service; do
        [[ -n "${id}" ]] || continue

        case "${service}" in
            planck|maxwell|loadgen)
                ids+=("${id}")
                ;;
        esac
    done <<<"${containers}"

    if ((${#ids[@]} == 0)); then
        return 0
    fi

    if ! output="$(
        timeout 5s docker stats \
            --no-stream \
            --format '{{json .}}' \
            "${ids[@]}"
    )"; then
        return 1
    fi

    # Timestamp the completed resource collection.
    timestamp="$(monitor_timestamp)"

    while IFS= read -r output_line; do
        [[ -n "${output_line}" ]] || continue

        printf '{"timestamp":"%s","stats":%s}\n' \
            "${timestamp}" \
            "${output_line}" \
            >>"${MONITOR_RESOURCE_FILE}"

    done <<<"${output}"
}

monitor_resource_loop() {
    trap - EXIT
    trap 'exit 0' INT TERM

    set +e

    local started
    local duration
    local remaining

    while true; do
        started="${SECONDS}"

        if ! monitor_collect_resources; then
            monitor_error "Resource sample unavailable"
        fi

        duration=$((SECONDS - started))

        remaining=$((MONITOR_RESOURCE_INTERVAL - duration))

        # Avoid spinning when Docker collection exceeds the
        # requested sampling interval.
        if ((remaining > 0)); then
            sleep "${remaining}"
        else
            sleep 0.2
        fi
    done
}

# ============================================================
# Workload monitoring
# ============================================================

monitor_loop() {
    local expected_orders="$1"

    trap - EXIT
    trap 'exit 0' INT TERM

    set +e

    local started="${SECONDS}"
    local previous_time="${started}"
    local previous_accepted=0
    local previous_published=0

    local have_previous=0

    local timestamp
    local collection_started
    local collection_duration
    local sleep_remaining

    local now
    local elapsed
    local interval

    local accepted
    local trades
    local published
    local consumed
    local unique_consumed
    local synchronized

    local lag
    local order_rate
    local event_rate
    local progress
    local remaining
    local eta

    local planck_output
    local maxwell_output

    local engine_record=""
    local feed_record=""
    local status_record=""

    local latest_engine
    local latest_feed
    local latest_status

    local engine_line
    local feed_line
    local status_line

    local engine_timestamp
    local feed_timestamp
    local status_timestamp

    local planck_requests
    local planck_retransmitted
    local planck_refused
    local planck_failures

    local maxwell_requests
    local maxwell_duplicates

    local planck_since
    local maxwell_since

    planck_since="$(monitor_timestamp)"
    maxwell_since="${planck_since}"

    while true; do
        collection_started="${SECONDS}"
        timestamp="$(monitor_timestamp)"

        # ----------------------------------------------------
        # Planck statistics
        # ----------------------------------------------------

        if planck_output="$(
            monitor_collect_logs planck "${planck_since}"
        )"; then
            planck_since="${timestamp}"

            latest_engine="$(
                monitor_latest_record "stats engine " \
                    <<<"${planck_output}"
            )"

            latest_feed="$(
                monitor_latest_record "stats feed " \
                    <<<"${planck_output}"
            )"

            if [[ -n "${latest_engine}" ]]; then
                engine_record="${latest_engine}"
            fi

            if [[ -n "${latest_feed}" ]]; then
                feed_record="${latest_feed}"
            fi
        else
            monitor_error "Planck log collection failed"
        fi

        # ----------------------------------------------------
        # Maxwell statistics
        # ----------------------------------------------------

        if maxwell_output="$(
            monitor_collect_logs maxwell "${maxwell_since}"
        )"; then
            maxwell_since="${timestamp}"

            latest_status="$(
                monitor_latest_record "status " \
                    <<<"${maxwell_output}"
            )"

            if [[ -n "${latest_status}" ]]; then
                status_record="${latest_status}"
            fi
        else
            monitor_error "Maxwell log collection failed"
        fi

        # Wait until both applications have emitted statistics.
        if [[ -z "${engine_record}" ||
              -z "${feed_record}" ||
              -z "${status_record}" ]]; then

            sleep "${MONITOR_INTERVAL}"
            continue
        fi

        # ----------------------------------------------------
        # Extract source timestamps
        # ----------------------------------------------------

        engine_timestamp="$(
            monitor_record_timestamp "${engine_record}"
        )"

        feed_timestamp="$(
            monitor_record_timestamp "${feed_record}"
        )"

        status_timestamp="$(
            monitor_record_timestamp "${status_record}"
        )"

        engine_line="$(
            monitor_record_message "${engine_record}"
        )"

        feed_line="$(
            monitor_record_message "${feed_record}"
        )"

        status_line="$(
            monitor_record_message "${status_record}"
        )"

        # ----------------------------------------------------
        # Extract workload counters
        # ----------------------------------------------------

        accepted="$(extract_field "${engine_line}" accepted)"
        trades="$(extract_field "${engine_line}" trades)"
        published="$(extract_field "${feed_line}" messages)"
        consumed="$(extract_field "${status_line}" events)"
        maxwell_duplicates="$(extract_field "${status_line}" duplicates)"

        synchronized="$(
            extract_field "${status_line}" synchronized
        )"

        synchronized="${synchronized:-unknown}"

        # Missing or malformed primary counters must not be
        # silently interpreted as zero.
        if ! monitor_valid_counter "${accepted}" ||
           ! monitor_valid_counter "${trades}" ||
           ! monitor_valid_counter "${published}" ||
           ! monitor_valid_counter "${consumed}" ||
           ! monitor_valid_counter "${maxwell_duplicates}"; then

            monitor_error "Invalid workload statistics"

            sleep "${MONITOR_INTERVAL}"
            continue
        fi

        # ----------------------------------------------------
        # Extract recovery counters
        # ----------------------------------------------------

        planck_requests="$(
            monitor_counter "$(
                extract_field "${feed_line}" retransmit_requests
            )"
        )"

        planck_retransmitted="$(
            monitor_counter "$(
                extract_field "${feed_line}" retransmitted
            )"
        )"

        planck_refused="$(
            monitor_counter "$(
                extract_field "${feed_line}" refused
            )"
        )"

        planck_failures="$(
            monitor_counter "$(
                extract_field "${feed_line}" send_failures
            )"
        )"

        maxwell_requests="$(
            monitor_counter "$(
                extract_field "${status_line}" retransmit_requests
            )"
        )"

        if ((maxwell_duplicates > consumed)); then
            monitor_error "Duplicate count exceeds raw consumed events"
            sleep "${MONITOR_INTERVAL}"
            continue
        fi

        unique_consumed=$((consumed - maxwell_duplicates))

        # ----------------------------------------------------
        # Calculate timing and throughput
        # ----------------------------------------------------

        now="${SECONDS}"
        elapsed=$((now - started))
        interval=$((now - previous_time))

        order_rate=0
        event_rate=0

        if ((have_previous == 1 && interval > 0)); then
            if ((accepted >= previous_accepted)); then
                order_rate=$(((accepted - previous_accepted) / interval))
            fi

            if ((published >= previous_published)); then
                event_rate=$(((published - previous_published) / interval))
            fi
        fi

        # These are independently sampled counters.
        # Preserve signed observed lag rather than concealing
        # asynchronous sampling by clamping negative values.
        # Raw consumption includes duplicate events.
        lag=$((published - unique_consumed))

        progress=$((accepted * 100 / expected_orders))

        if ((progress > 100)); then
            progress=100
        fi

        remaining=$((expected_orders - accepted))

        if ((remaining < 0)); then
            remaining=0
        fi

        eta=-1

        if ((remaining == 0)); then
            eta=0
        elif ((order_rate > 0)); then
            eta=$(((remaining + order_rate - 1) / order_rate))
        fi

        timestamp="$(monitor_timestamp)"

        # ----------------------------------------------------
        # Persist workload statistics
        # ----------------------------------------------------

        local sample

        sample="${timestamp},${elapsed}"
        sample+=",${accepted},${trades}"
        sample+=",${published},${consumed}"
        sample+=",${lag},${order_rate},${event_rate}"
        sample+=",${progress},${eta},${synchronized}"
        sample+=",${interval}"
        sample+=",${engine_timestamp}"
        sample+=",${feed_timestamp}"
        sample+=",${status_timestamp}"
        sample+=",${planck_requests}"
        sample+=",${planck_retransmitted}"
        sample+=",${planck_refused}"
        sample+=",${planck_failures}"
        sample+=",${maxwell_requests}"
        sample+=",${maxwell_duplicates}"
        sample+=",${unique_consumed}"

        printf '%s\n' "${sample}" \
            >>"${MONITOR_PROGRESS_FILE}"

        # ----------------------------------------------------
        # Display progress
        # ----------------------------------------------------

        monitor_log \
            "elapsed=${elapsed}s" \
            "progress=${progress}%" \
            "orders=${accepted}/${expected_orders}" \
            "rate=${order_rate}/s" \
            "trades=${trades}" \
            "events=${unique_consumed}/${published}" \
            "raw_consumed=${consumed}" \
            "observed_lag=${lag}" \
            "eta=${eta}s" \
            "sync=${synchronized}" \
            "requests=${maxwell_requests}" \
            "duplicates=${maxwell_duplicates}"

        previous_time="${now}"
        previous_accepted="${accepted}"
        previous_published="${published}"

        have_previous=1

        # Account for time spent collecting and processing
        # statistics before sleeping.
        collection_duration=$((SECONDS - collection_started))

        sleep_remaining=$((MONITOR_INTERVAL - collection_duration))

        if ((sleep_remaining > 0)); then
            sleep "${sleep_remaining}"
        else
            sleep 0.2
        fi
    done
}

# ============================================================
# Monitoring lifecycle
# ============================================================

start_monitoring() {
    local expected_orders="$1"

    require_positive_integer \
        "Expected monitored orders" \
        "${expected_orders}"

    if [[ -n "${MONITOR_PID}" ||
          -n "${MONITOR_RESOURCE_PID}" ]]; then
        die "Monitoring has already been started"
    fi

    MONITOR_PROJECT="$(compose_env COMPOSE_PROJECT_NAME faraday)"

    monitor_initialize

    log "Starting continuous monitoring"
    log "Workload interval: ${MONITOR_INTERVAL}s"
    log "Resource interval: ${MONITOR_RESOURCE_INTERVAL}s"
    log "Progress file: ${MONITOR_PROGRESS_FILE}"
    log "Resource file: ${MONITOR_RESOURCE_FILE}"
    log "Monitoring error file: ${MONITOR_ERROR_FILE}"

    monitor_loop "${expected_orders}" \
        2>>"${MONITOR_ERROR_FILE}" &

    MONITOR_PID=$!

    monitor_resource_loop \
        2>>"${MONITOR_ERROR_FILE}" &

    MONITOR_RESOURCE_PID=$!

    log "Workload monitoring PID: ${MONITOR_PID}"
    log "Resource monitoring PID: ${MONITOR_RESOURCE_PID}"
}

stop_monitoring() {
    if [[ -z "${MONITOR_PID}" &&
          -z "${MONITOR_RESOURCE_PID}" ]]; then
        return 0
    fi

    log "Stopping continuous monitoring"

    local pid

    # Signal both processes before waiting for either.
    for pid in "${MONITOR_PID}" "${MONITOR_RESOURCE_PID}"; do
        [[ -n "${pid}" ]] || continue

        if kill -0 "${pid}" 2>/dev/null; then
            kill -TERM "${pid}" 2>/dev/null || true
        fi
    done

    for pid in "${MONITOR_PID}" "${MONITOR_RESOURCE_PID}"; do
        [[ -n "${pid}" ]] || continue

        wait "${pid}" 2>/dev/null || true
    done

    MONITOR_PID=""
    MONITOR_RESOURCE_PID=""

    log "Continuous monitoring stopped"
}

