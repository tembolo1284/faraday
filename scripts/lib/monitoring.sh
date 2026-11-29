#!/usr/bin/env bash

# Continuous resource and workload monitoring.
#
# Shared configuration is provided by lib/common.sh.
# Container helpers are provided by lib/compose.sh.
# Statistics parsing is provided by lib/assertions.sh.
#
# shellcheck disable=SC2154

MONITOR_PID=""
MONITOR_INTERVAL=2

monitor_timestamp() {
    date -u '+%Y-%m-%dT%H:%M:%SZ'
}

monitor_log() {
    printf '[faraday:monitor] %s\n' "$*"
}

monitor_counter() {
    local value="$1"

    if [[ "${value}" =~ ^[0-9]+$ ]]; then
        printf '%s\n' "${value}"
    else
        printf '0\n'
    fi
}

monitor_initialize() {
    MONITOR_INTERVAL="${TEST_MONITOR_INTERVAL:-2}"

    require_positive_integer \
        "Monitoring interval" \
        "${MONITOR_INTERVAL}"

    MONITOR_PROGRESS_FILE="${ARTIFACT_DIR}/progress.csv"
    MONITOR_RESOURCE_FILE="${ARTIFACT_DIR}/resources.jsonl"
    MONITOR_ERROR_FILE="${ARTIFACT_DIR}/monitoring-errors.log"

    printf '%s\n' \
        'timestamp,elapsed_seconds,accepted_orders,executed_trades,published_events,consumed_events,observed_lag,orders_per_second,events_per_second,progress_percent,eta_seconds,synchronized' \
        >"${MONITOR_PROGRESS_FILE}"

    : >"${MONITOR_RESOURCE_FILE}"
    : >"${MONITOR_ERROR_FILE}"
}

monitor_collect_resources() {
    local timestamp="$1"
    local service
    local id
    local output
    local output_line

    local -a ids=()

    for service in planck maxwell; do
        id="$(container_id "${service}")"

        if [[ -n "${id}" ]] && container_running "${service}"; then
            ids+=("${id}")
        fi
    done

    # Include the temporary load generator container.
    while IFS= read -r id; do
        if [[ -n "${id}" ]]; then
            ids+=("${id}")
        fi
    done < <(
        timeout 5s docker ps \
            --filter "label=com.docker.compose.project=${MONITOR_PROJECT}" \
            --filter "label=com.docker.compose.service=loadgen" \
            --format '{{.ID}}'
    )

    if (( ${#ids[@]} == 0 )); then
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

    while IFS= read -r output_line; do
        [[ -n "${output_line}" ]] || continue

        printf '{"timestamp":"%s","stats":%s}\n' \
            "${timestamp}" \
            "${output_line}" \
            >>"${MONITOR_RESOURCE_FILE}"
    done <<<"${output}"
}

monitor_loop() {
    local expected_orders="$1"

    local started="${SECONDS}"
    local previous_time="${started}"
    local previous_accepted=0
    local previous_published=0

    local timestamp
    local now
    local elapsed
    local interval

    local accepted
    local trades
    local published
    local consumed
    local synchronized

    local lag
    local order_rate
    local event_rate
    local progress
    local remaining
    local eta

    local planck_output
    local maxwell_output

    local engine_line=""
    local feed_line=""
    local status_line=""

    local latest_engine
    local latest_feed
    local latest_status

    local planck_since
    local maxwell_since

    planck_since="$(monitor_timestamp)"
    maxwell_since="${planck_since}"

    # Do not inherit the parent test's cleanup handlers.
    trap - EXIT
    trap 'exit 0' INT TERM

    # Monitoring is best-effort and must not terminate the test.
    set +e

    while true; do
        timestamp="$(monitor_timestamp)"

        # Collect new Planck statistics.
        if planck_output="$(
            timeout 5s "${COMPOSE[@]}" logs \
                --no-color \
                --no-log-prefix \
                --since "${planck_since}" \
                planck
        )"; then
            planck_since="${timestamp}"

            latest_engine="$(
                awk '/^stats engine / { line=$0 }
                     END { print line }' \
                    <<<"${planck_output}"
            )"

            latest_feed="$(
                awk '/^stats feed / { line=$0 }
                     END { print line }' \
                    <<<"${planck_output}"
            )"

            if [[ -n "${latest_engine}" ]]; then
                engine_line="${latest_engine}"
            fi

            if [[ -n "${latest_feed}" ]]; then
                feed_line="${latest_feed}"
            fi
        else
            printf '%s Planck log collection failed\n' \
                "${timestamp}" >&2
        fi

        # Collect new Maxwell statistics.
        if maxwell_output="$(
            timeout 5s "${COMPOSE[@]}" logs \
                --no-color \
                --no-log-prefix \
                --since "${maxwell_since}" \
                maxwell
        )"; then
            maxwell_since="${timestamp}"

            latest_status="$(
                awk '/^status / { line=$0 }
                     END { print line }' \
                    <<<"${maxwell_output}"
            )"

            if [[ -n "${latest_status}" ]]; then
                status_line="${latest_status}"
            fi
        else
            printf '%s Maxwell log collection failed\n' \
                "${timestamp}" >&2
        fi

        # Wait until both services have emitted statistics.
        if [[ -z "${engine_line}" ||
              -z "${feed_line}" ||
              -z "${status_line}" ]]; then

            if ! monitor_collect_resources "${timestamp}"; then
                printf '%s Resource sample unavailable\n' \
                    "${timestamp}" >&2
            fi

            sleep "${MONITOR_INTERVAL}"
            continue
        fi

        accepted="$(
            monitor_counter \
                "$(extract_field "${engine_line}" accepted)"
        )"

        trades="$(
            monitor_counter \
                "$(extract_field "${engine_line}" trades)"
        )"

        published="$(
            monitor_counter \
                "$(extract_field "${feed_line}" messages)"
        )"

        consumed="$(
            monitor_counter \
                "$(extract_field "${status_line}" events)"
        )"

        synchronized="$(
            extract_field "${status_line}" synchronized
        )"

        synchronized="${synchronized:-unknown}"

        # Calculate elapsed time and sampling interval.
        now="${SECONDS}"
        elapsed=$((now - started))
        interval=$((now - previous_time))

        if (( interval < 1 )); then
            interval=1
        fi

        # Observed lag may be negative because the two services
        # emit their statistics independently.
        lag=$((published - consumed))

        # Calculate interval throughput.
        order_rate=0
        event_rate=0

        if (( accepted >= previous_accepted )); then
            order_rate=$(((accepted - previous_accepted) / interval))
        fi

        if (( published >= previous_published )); then
            event_rate=$(((published - previous_published) / interval))
        fi

        # Calculate workload completion percentage.
        progress=$((accepted * 100 / expected_orders))

        if (( progress > 100 )); then
            progress=100
        fi

        remaining=$((expected_orders - accepted))

        if (( remaining < 0 )); then
            remaining=0
        fi

        # Estimate remaining workload duration.
        # An ETA of -1 indicates that no estimate is available.
        eta=-1

        if (( remaining == 0 )); then
            eta=0
        elif (( order_rate > 0 )); then
            eta=$(((remaining + order_rate - 1) / order_rate))
        fi

        # Persist the workload sample.
        printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
            "${timestamp}" \
            "${elapsed}" \
            "${accepted}" \
            "${trades}" \
            "${published}" \
            "${consumed}" \
            "${lag}" \
            "${order_rate}" \
            "${event_rate}" \
            "${progress}" \
            "${eta}" \
            "${synchronized}" \
            >>"${MONITOR_PROGRESS_FILE}"

        # Display progress directly in the terminal.
        monitor_log \
            "elapsed=${elapsed}s" \
            "progress=${progress}%" \
            "orders=${accepted}/${expected_orders}" \
            "rate=${order_rate}/s" \
            "trades=${trades}" \
            "events=${consumed}/${published}" \
            "lag=${lag}" \
            "eta=${eta}s" \
            "sync=${synchronized}"

        # Preserve counters for the next interval.
        previous_time="${now}"
        previous_accepted="${accepted}"
        previous_published="${published}"

        # Collect Docker resource utilization.
        if ! monitor_collect_resources "${timestamp}"; then
            printf '%s Resource sample unavailable\n' \
                "${timestamp}" >&2
        fi

        sleep "${MONITOR_INTERVAL}"
    done
}

start_monitoring() {
    local expected_orders="$1"

    require_positive_integer \
        "Expected monitored orders" \
        "${expected_orders}"

    if [[ -n "${MONITOR_PID}" ]]; then
        die "Monitoring has already been started"
    fi

    MONITOR_PROJECT="$(compose_env COMPOSE_PROJECT_NAME faraday)"

    monitor_initialize

    log "Starting continuous monitoring"
    log "Monitoring interval: ${MONITOR_INTERVAL}s"
    log "Progress file: ${MONITOR_PROGRESS_FILE}"
    log "Resource file: ${MONITOR_RESOURCE_FILE}"
    log "Monitoring error file: ${MONITOR_ERROR_FILE}"

    monitor_loop "${expected_orders}" \
        2>>"${MONITOR_ERROR_FILE}" &

    MONITOR_PID=$!

    log "Monitoring PID: ${MONITOR_PID}"
}

stop_monitoring() {
    if [[ -z "${MONITOR_PID}" ]]; then
        return 0
    fi

    log "Stopping continuous monitoring"

    if kill -0 "${MONITOR_PID}" 2>/dev/null; then
        kill -TERM "${MONITOR_PID}" 2>/dev/null || true
    fi

    wait "${MONITOR_PID}" 2>/dev/null || true

    MONITOR_PID=""

    log "Continuous monitoring stopped"
}

