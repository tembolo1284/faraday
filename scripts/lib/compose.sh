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

    container_running "${service}" ||
        die "${service} is not running"
}

# ============================================================
# Artifact collection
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

collect_container_stats() {
    local destination="$1"
    local service
    local id
    local -a ids=()

    for service in planck maxwell; do
        id="$(container_id "${service}")" || return 1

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
        "${ids[@]}" >>"${destination}"
}

# ============================================================
# Readiness detection
# ============================================================

wait_for_log() {
    local service="$1"
    local pattern="$2"
    local deadline=$((SECONDS + STARTUP_TIMEOUT))
    local output

    log "Waiting for ${service} readiness"

    while (( SECONDS < deadline )); do
        ensure_running "${service}"

        output="$(
            "${COMPOSE[@]}" logs \
                --no-color \
                --no-log-prefix \
                "${service}" 2>&1
        )" || die "Cannot read ${service} logs"

        if grep -Eq -- "${pattern}" <<<"${output}"; then
            log "${service} is ready"
            return 0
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

    existing="$(
        "${COMPOSE[@]}" --profile tools ps -a -q
    )" || die "Cannot inspect existing Compose containers"

    [[ -z "${existing}" ]] ||
        die "Existing Faraday containers found; run docker compose down first"
}

claim_stack() {
    ensure_clean_stack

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

    "${COMPOSE[@]}" up -d "${service}" ||
        die "Failed to start ${service}"
}

start_planck() {
    start_service planck

    wait_for_log planck '^ready$'
}

start_maxwell() {
    start_service maxwell

    wait_for_log \
        maxwell '^Maxwell server listening on '
}

start_live_stack() {
    # Start the market data consumer before the producer
    # so that initial upstream events are not missed.

    start_maxwell
    start_planck
}

# ============================================================
# Graceful shutdown
# ============================================================

stop_service() {
    local service="$1"

    (( STACK_OWNED == 1 )) ||
        die "Cannot stop services without stack ownership"

    log "Stopping ${service}"

    "${COMPOSE[@]}" stop \
        -t "${SHUTDOWN_TIMEOUT}" \
        "${service}" ||
        die "Failed to stop ${service}"
}

stop_trading_services() {
    # Call only after the workload has completed and
    # upstream/downstream convergence has been established.

    stop_service maxwell
    stop_service planck

    collect_logs
}

# ============================================================
# Automatic cleanup
# ============================================================

cleanup() {
    local rc=$?
    local cleanup_rc=0

    trap - EXIT
    trap '' INT TERM

    set +e

    if (( STACK_OWNED == 1 )); then
        "${COMPOSE[@]}" stop \
            -t "${SHUTDOWN_TIMEOUT}" \
            maxwell planck \
            >"${ARTIFACT_DIR}/shutdown.log" 2>&1

        collect_logs

        "${COMPOSE[@]}" --profile tools down \
            --remove-orphans \
            >"${ARTIFACT_DIR}/cleanup.log" 2>&1

        cleanup_rc=$?

        if (( cleanup_rc != 0 )); then
            log "WARNING: Compose cleanup failed"

            if (( rc == 0 )); then
                rc=1
            fi
        fi

        STACK_OWNED=0
    fi

    if (( rc == 0 )); then
        log "${TEST_NAME^^} TEST PASSED"
    else
        log "${TEST_NAME^^} TEST FAILED (exit=${rc})"
    fi

    log "Artifacts: ${ARTIFACT_DIR}"

    exit "${rc}"
}

install_cleanup_traps() {
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
}
