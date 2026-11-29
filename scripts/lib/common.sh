#!/usr/bin/env bash

# ============================================================
# Faraday shared test configuration and utilities
# ============================================================

log() {
    printf '[faraday:%s] %s\n' \
        "${TEST_NAME:-common}" "$*"
}

die() {
    printf '[faraday:%s] ERROR: %s\n' \
        "${TEST_NAME:-common}" "$*" >&2

    exit 1
}

require_command() {
    command -v "$1" >/dev/null 2>&1 ||
        die "Required command not found: $1"
}

require_positive_integer() {
    local name="$1"
    local value="$2"

    [[ "${value}" =~ ^[1-9][0-9]*$ ]] ||
        die "${name} must be a positive integer: ${value}"
}

require_nonnegative_integer() {
    local name="$1"
    local value="$2"

    [[ "${value}" =~ ^(0|[1-9][0-9]*)$ ]] ||
        die "${name} must be a nonnegative integer: ${value}"
}

# ============================================================
# Compose environment
# ============================================================

compose_env() {
    local key="$1"
    local fallback="${2:-}"
    local value

    value="$(
        awk -v key="${key}" '
            index($0, key "=") == 1 {
                print substr($0, length(key) + 2)
                exit
            }
        ' <<<"${COMPOSE_ENVIRONMENT}"
    )"

    printf '%s\n' "${value:-${fallback}}"
}

# ============================================================
# Test initialization
# ============================================================

init_test() {
    TEST_NAME="$1"

    [[ "${TEST_NAME}" =~ ^[a-z][a-z0-9-]*$ ]] ||
        die "Invalid test name: ${TEST_NAME}"

    ROOT_DIR="$(
        cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." &&
        pwd
    )"

    cd "${ROOT_DIR}" || die "Cannot enter project root"

    RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"

    ARTIFACT_DIR="${ROOT_DIR}/artifacts/${TEST_NAME}/${RUN_ID}"

    # Shared artifact paths consumed by other test libraries.
    # shellcheck disable=SC2034
    PLANCK_LOG="${ARTIFACT_DIR}/planck.log"
    # shellcheck disable=SC2034
    MAXWELL_LOG="${ARTIFACT_DIR}/maxwell.log"
    # shellcheck disable=SC2034
    LOADGEN_LOG="${ARTIFACT_DIR}/loadgen.log"

    COMPOSE=(docker compose)

    # Container ownership is managed by lib/compose.sh.
    # shellcheck disable=SC2034
    STACK_OWNED=0

    require_command docker
    require_command awk
    require_command grep
    require_command timeout
    require_command date

    docker info >/dev/null 2>&1 ||
        die "Docker daemon is unavailable"

    "${COMPOSE[@]}" config --quiet

    COMPOSE_ENVIRONMENT="$(
        "${COMPOSE[@]}" config --environment
    )"

    # --------------------------------------------------------
    # Timeouts
    # --------------------------------------------------------

    STARTUP_TIMEOUT="$(
        compose_env STARTUP_TIMEOUT_SECONDS 30
    )"

    CONVERGENCE_TIMEOUT="$(
        compose_env CONVERGENCE_TIMEOUT_SECONDS 30
    )"

    RECOVERY_TIMEOUT="$(
        compose_env RECOVERY_TIMEOUT_SECONDS 120
    )"

    SHUTDOWN_TIMEOUT="$(
        compose_env SHUTDOWN_TIMEOUT_SECONDS 15
    )"

    LOADGEN_TIMEOUT="$(
        compose_env LOADGEN_TIMEOUT_SECONDS 120
    )"

    require_positive_integer \
        STARTUP_TIMEOUT "${STARTUP_TIMEOUT}"

    require_positive_integer \
        CONVERGENCE_TIMEOUT "${CONVERGENCE_TIMEOUT}"

    require_positive_integer \
        RECOVERY_TIMEOUT "${RECOVERY_TIMEOUT}"

    require_positive_integer \
        SHUTDOWN_TIMEOUT "${SHUTDOWN_TIMEOUT}"

    require_positive_integer \
        LOADGEN_TIMEOUT "${LOADGEN_TIMEOUT}"

    # --------------------------------------------------------
    # Market configuration
    # --------------------------------------------------------

    MARKET_SYMBOLS="$(
        compose_env MARKET_SYMBOLS 8
    )"

    MARKET_BAND_LOW="$(
        compose_env MARKET_BAND_LOW 0
    )"

    MARKET_BAND_TICKS="$(
        compose_env MARKET_BAND_TICKS 65536
    )"

    require_positive_integer \
        MARKET_SYMBOLS "${MARKET_SYMBOLS}"

    require_nonnegative_integer \
        MARKET_BAND_LOW "${MARKET_BAND_LOW}"

    require_positive_integer \
        MARKET_BAND_TICKS "${MARKET_BAND_TICKS}"

    # --------------------------------------------------------
    # Load generator configuration
    # --------------------------------------------------------

    LOADGEN_ORDERS="$(
        compose_env LOADGEN_ORDERS 20000
    )"

    LOADGEN_WARMUP="$(
        compose_env LOADGEN_WARMUP 1000
    )"

    LOADGEN_SESSIONS="$(
        compose_env LOADGEN_SESSIONS 1
    )"

    LOADGEN_WINDOW="$(
        compose_env LOADGEN_WINDOW 1
    )"

    LOADGEN_CLIENT_ID="$(
        compose_env LOADGEN_CLIENT_ID 1000
    )"

    require_positive_integer \
        LOADGEN_ORDERS "${LOADGEN_ORDERS}"

    require_nonnegative_integer \
        LOADGEN_WARMUP "${LOADGEN_WARMUP}"

    require_positive_integer \
        LOADGEN_SESSIONS "${LOADGEN_SESSIONS}"

    require_positive_integer \
        LOADGEN_WINDOW "${LOADGEN_WINDOW}"

    require_positive_integer \
        LOADGEN_CLIENT_ID "${LOADGEN_CLIENT_ID}"

    # --------------------------------------------------------
    # Recovery configuration
    # --------------------------------------------------------

    HISTORY_CAPACITY="${PLANCK_HISTORY_CAPACITY:-65536}"

    require_positive_integer \
        HISTORY_CAPACITY "${HISTORY_CAPACITY}"

    # --------------------------------------------------------
    # Artifacts
    # --------------------------------------------------------

    mkdir -p "${ARTIFACT_DIR}"

    "${COMPOSE[@]}" config \
        >"${ARTIFACT_DIR}/compose.resolved.yaml"

    # --------------------------------------------------------
    # Configuration summary
    # --------------------------------------------------------

    log "Run ID: ${RUN_ID}"
    log "Artifacts: ${ARTIFACT_DIR}"

    log "Market instruments: ${MARKET_SYMBOLS}"

    log "Load generator orders: ${LOADGEN_ORDERS}"
    log "Load generator warmup: ${LOADGEN_WARMUP}"
    log "Load generator sessions: ${LOADGEN_SESSIONS}"
    log "Load generator window: ${LOADGEN_WINDOW}"
    log "Load generator client ID: ${LOADGEN_CLIENT_ID}"

    log "Retransmission history: ${HISTORY_CAPACITY}"
    log "Load generator timeout: ${LOADGEN_TIMEOUT}s"
}
