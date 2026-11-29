#!/usr/bin/env bash

# ============================================================
# Faraday shared Docker Compose lifecycle management
# ============================================================

# Shared configuration is provided by lib/common.sh.
# shellcheck disable=SC2154

# ============================================================
# Container inspection
# ============================================================

container_id() {
    local service="$1"

    "${COMPOSE[@]}" ps -a -q "${service}"
}

container_running() {
    local service="$1"
    local id
    local state

    id="$(container_id "${service}")" || return 1

    [[ -n "${id}" ]] || return 1

    state="$(
        docker inspect \
            --format '{{.State.Running}}' \
            "${id}"
    )" || return 1

    [[ "${state}" == "true" ]]
}

container_exit_code() {
    local service="$1"
    local id

    id="$(container_id "${service}")" ||
        die "Cannot inspect service: ${service}"

    [[ -n "${id}" ]] ||
        die "Container not found: ${service}"

    docker inspect \
        --format '{{.State.ExitCode}}' \
        "${id}"
}

ensure_running() {
    local service="$1"

    if ! container_running "${service}"; then
        die "Container is not running: ${service}"
    fi
}

# ============================================================
# Log collection
# ============================================================

collect_service_log() {
    local service="$1"
    local destination="$2"

    "${COMPOSE[@]}" logs \
        --no-color \
        --no-log-prefix \
        "${service}" \
        >"${destination}" 2>&1
}

collect_logs() {
    collect_service_log \
        planck "${PLANCK_LOG}" || true

    collect_service_log \
        maxwell "${MAXWELL_LOG}" || true

    "${COMPOSE[@]}" --profile tools ps -a \
        >"${ARTIFACT_DIR}/containers.txt" 2>&1 || true
}

# ============================================================
# Resource collection
# ============================================================

collect_container_stats() {
    local destination="$1"
    local service
    local id

    local -a ids=()

    for service in planck maxwell; do
        id="$(container_id "${service}")"

        if [[ -n "${id}" ]] &&
            container_running "${service}"; then
            ids+=("${id}")
        fi
    done

    if (( ${#ids[@]} == 0 )); then
        return 0
    fi

    docker stats \
        --no-stream \
        --format '{{json .}}' \
        "${ids[@]}" \
        >>"${destination}"
}

# ============================================================
# Service readiness
# ============================================================

wait_for_log() {
    local service="$1"
    local pattern="$2"

    local deadline=$((SECONDS + STARTUP_TIMEOUT))
    local output

    log "Waiting for ${service} readiness"

    while (( SECONDS < deadline )); do
        ensure_running "${service}"

        if output="$(
            "${COMPOSE[@]}" logs \
                --no-color \
                --no-log-prefix \
                "${service}" 2>&1
        )"; then
            if grep -Eq "${pattern}" <<<"${output}"; then
                log "${service} is ready"
                return 0
            fi
        fi

        sleep 1
    done

    collect_logs

    die "Timed out waiting for ${service} readiness"
}

# ============================================================
# Stack ownership
# ============================================================

ensure_clean_stack() {
    local existing

    if ! existing="$(
        "${COMPOSE[@]}" --profile tools ps -a -q
    )"; then
        die "Unable to inspect existing Compose containers"
    fi

    if [[ -n "${existing}" ]]; then
        die "Existing Compose containers found; clean the stack before testing"
    fi
}

claim_stack() {
    ensure_clean_stack

    # shellcheck disable=SC2034
    STACK_OWNED=1
}

# ============================================================
# Service startup
# ============================================================

start_service() {
    local service="$1"

    (( STACK_OWNED == 1 )) ||
        die "Cannot start services without stack ownership"

    log "Starting ${service}"

    "${COMPOSE[@]}" up -d "${service}"
}

start_planck() {
    start_service planck

    wait_for_log \
        planck \
        '^ready$'
}

start_maxwell() {
    start_service maxwell

    wait_for_log \
        maxwell \
        '^Maxwell server listening on '
}

start_live_stack() {
    # Start the consumer before the producer to avoid
    # losing initial market data messages.
    start_maxwell
    start_planck
}

# ============================================================
# Service shutdown
# ============================================================

stop_service() {
    local service="$1"

    (( STACK_OWNED == 1 )) ||
        die "Cannot stop services without stack ownership"

    log "Stopping ${service}"

    "${COMPOSE[@]}" stop \
        -t "${SHUTDOWN_TIMEOUT}" \
        "${service}"
}

stop_trading_services() {
    stop_service maxwell
    stop_service planck

    collect_logs
}

# ============================================================
# Test cleanup
# ============================================================

cleanup() {
    local rc=$?

    # Prevent recursive cleanup and additional interruptions.
    trap - EXIT
    trap '' INT TERM

    # Cleanup must continue even if an individual operation fails.
    set +e

    # Stop background monitoring before shutting down containers.
    #
    # Not every test sources lib/monitoring.sh, so check whether
    # the function is available before invoking it.
    if declare -F stop_monitoring >/dev/null 2>&1; then
        stop_monitoring
    fi

    if (( STACK_OWNED == 1 )); then

        # Gracefully stop the trading services.
        "${COMPOSE[@]}" stop \
            -t "${SHUTDOWN_TIMEOUT}" \
            maxwell planck \
            >"${ARTIFACT_DIR}/shutdown.log" 2>&1

        # Preserve final service logs and container state.
        collect_logs

        # Remove containers, networks and orphaned services.
        if ! "${COMPOSE[@]}" --profile tools down \
            --remove-orphans \
            >"${ARTIFACT_DIR}/cleanup.log" 2>&1; then

            log "WARNING: Docker Compose cleanup failed"

            if (( rc == 0 )); then
                rc=1
            fi
        fi

        STACK_OWNED=0
    fi

    # Report the final test outcome.
    if (( rc == 0 )); then
        log "${TEST_NAME^^} TEST PASSED"
    else
        log "${TEST_NAME^^} TEST FAILED (exit=${rc})"
    fi

    log "Artifacts: ${ARTIFACT_DIR}"

    exit "${rc}"
}

# ============================================================
# Signal and exit handlers
# ============================================================

install_cleanup_traps() {
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
}
