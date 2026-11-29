#!/usr/bin/env bash

set -Eeuo pipefail

# ============================================================
# Faraday end-to-end integration smoke test
# ============================================================

ROOT_DIR="$(
    cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &&
    pwd
)"
readonly ROOT_DIR

cd "${ROOT_DIR}"

RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
readonly RUN_ID

readonly ARTIFACT_DIR="${ROOT_DIR}/artifacts/smoke/${RUN_ID}"

readonly PLANCK_LOG="${ARTIFACT_DIR}/planck.log"
readonly MAXWELL_LOG="${ARTIFACT_DIR}/maxwell.log"
readonly LOADGEN_LOG="${ARTIFACT_DIR}/loadgen.log"

readonly STARTUP_TIMEOUT="${STARTUP_TIMEOUT_SECONDS:-30}"
readonly CONVERGENCE_TIMEOUT="${CONVERGENCE_TIMEOUT_SECONDS:-30}"
readonly SHUTDOWN_TIMEOUT="${SHUTDOWN_TIMEOUT_SECONDS:-15}"
readonly LOADGEN_TIMEOUT="${LOADGEN_TIMEOUT_SECONDS:-120}"

STACK_OWNED=0

COMPOSE=(docker compose)

# ============================================================
# Logging and assertions
# ============================================================

log() {
    printf '[faraday:smoke] %s\n' "$*"
}

die() {
    printf '[faraday:smoke] ERROR: %s\n' "$*" >&2
    exit 1
}

assert_equal() {
    local description="$1"
    local expected="$2"
    local actual="$3"

    [[ "${actual}" == "${expected}" ]] ||
        die "${description}: expected=${expected}, actual=${actual}"

    log "PASS: ${description} = ${actual}"
}

assert_positive() {
    local description="$1"
    local actual="$2"

    [[ "${actual}" =~ ^[0-9]+$ ]] ||
        die "${description}: invalid integer '${actual}'"

    (( actual > 0 )) ||
        die "${description}: expected a positive value"

    log "PASS: ${description} = ${actual}"
}

require_command() {
    command -v "$1" >/dev/null 2>&1 ||
        die "Required command not found: $1"
}

# ============================================================
# Log collection and cleanup
# ============================================================

collect_logs() {
    "${COMPOSE[@]}" logs \
        --no-color \
        --no-log-prefix \
        planck >"${PLANCK_LOG}" 2>&1 || true

    "${COMPOSE[@]}" logs \
        --no-color \
        --no-log-prefix \
        maxwell >"${MAXWELL_LOG}" 2>&1 || true

    "${COMPOSE[@]}" ps -a \
        >"${ARTIFACT_DIR}/containers.txt" 2>&1 || true
}

cleanup() {
    local rc=$?

    trap - EXIT
    set +e

    if (( STACK_OWNED == 1 )); then
        "${COMPOSE[@]}" stop \
            -t "${SHUTDOWN_TIMEOUT}" \
            maxwell planck >/dev/null 2>&1

        collect_logs

        "${COMPOSE[@]}" down \
            --remove-orphans \
            >"${ARTIFACT_DIR}/cleanup.log" 2>&1

        local cleanup_rc=$?

        if (( cleanup_rc != 0 && rc == 0 )); then
            rc=1
        fi
    fi

    if (( rc == 0 )); then
        log "SMOKE TEST PASSED"
    else
        log "SMOKE TEST FAILED (exit=${rc})"
    fi

    log "Artifacts: ${ARTIFACT_DIR}"

    exit "${rc}"
}

# ============================================================
# Container state
# ============================================================

container_id() {
    "${COMPOSE[@]}" ps -a -q "$1"
}

container_running() {
    local id

    id="$(container_id "$1")"

    [[ -n "${id}" ]] || return 1

    [[ "$(
        docker inspect \
            --format '{{.State.Running}}' \
            "${id}"
    )" == "true" ]]
}

container_exit_code() {
    local id

    id="$(container_id "$1")"

    [[ -n "${id}" ]] ||
        die "Container not found: $1"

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
# Readiness checks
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
                "${service}"
        )"

        if grep -Eq "${pattern}" <<<"${output}"; then
            log "${service} is ready"
            return 0
        fi

        sleep 1
    done

    die "Startup timeout for ${service}"
}

# ============================================================
# Log parsing
# ============================================================

latest_line() {
    local file="$1"
    local prefix="$2"

    awk -v prefix="${prefix}" '
        index($0, prefix) == 1 {
            line = $0
        }
        END {
            if (line != "") {
                print line
            }
        }
    ' "${file}"
}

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

summary_value() {
    local key="$1"

    awk -v prefix="${key}: " '
        index($0, prefix) == 1 {
            value = substr($0, length(prefix) + 1)
        }
        END {
            print value
        }
    ' "${MAXWELL_LOG}"
}

# ============================================================
# Load generation
# ============================================================

run_loadgen() {
    local rc=0

    log "Starting load generator"

    timeout "${LOADGEN_TIMEOUT}" \
        "${COMPOSE[@]}" run \
        --rm \
        -T \
        --interactive=false \
        loadgen \
        </dev/null \
        >"${LOADGEN_LOG}" 2>&1 || rc=$?

    cat "${LOADGEN_LOG}"

    if (( rc == 124 )); then
        log "ERROR: Load generator exceeded ${LOADGEN_TIMEOUT}s timeout"
        return "${rc}"
    fi

    if (( rc != 0 )); then
        log "ERROR: Load generator failed (exit=${rc})"
        return "${rc}"
    fi

    log "Load generator completed"
}

# ============================================================
# Convergence
# ============================================================

wait_for_convergence() {
    local deadline=$((SECONDS + CONVERGENCE_TIMEOUT))

    local feed_line
    local engine_line
    local gateway_line
    local status_line

    local published
    local consumed
    local next_expected
    local synchronized
    local resting
    local sessions
    local accepted
    local expected_orders

    local previous_published=""
    local stable_samples=0

    expected_orders=$(( (LOADGEN_ORDERS + LOADGEN_WARMUP) * LOADGEN_SESSIONS ))

    log "Waiting for market data convergence"

    while (( SECONDS < deadline )); do
        ensure_running planck
        ensure_running maxwell

        collect_logs

        feed_line="$(latest_line "${PLANCK_LOG}" "stats feed ")"
        engine_line="$(latest_line "${PLANCK_LOG}" "stats engine ")"
        gateway_line="$(latest_line "${PLANCK_LOG}" "stats gateway ")"
        status_line="$(latest_line "${MAXWELL_LOG}" "status ")"

        published="$(extract_field "${feed_line}" messages)"
        consumed="$(extract_field "${status_line}" events)"
        next_expected="$(extract_field "${status_line}" next_expected)"
        synchronized="$(extract_field "${status_line}" synchronized)"
        resting="$(extract_field "${engine_line}" resting)"
        sessions="$(extract_field "${gateway_line}" sessions)"
        accepted="$(extract_field "${engine_line}" accepted)"

        if [[ "${published}" =~ ^[0-9]+$ ]] &&
           [[ "${consumed}" =~ ^[0-9]+$ ]] &&
           [[ "${next_expected}" =~ ^[0-9]+$ ]] &&
           (( published > 0 )) &&
           (( published == consumed )) &&
           (( next_expected == published + 1 )) &&
           [[ "${synchronized}" == "true" ]] &&
           [[ "${resting}" == "0" ]] &&
           [[ "${sessions}" == "0" ]] &&
           [[ "${accepted}" == "${expected_orders}" ]]; then

            if [[ "${published}" == "${previous_published}" ]]; then
                stable_samples=$((stable_samples + 1))
            else
                stable_samples=1
            fi

            if (( stable_samples >= 3 )); then
                log "Converged at ${published} events"
                return 0
            fi
        else
            stable_samples=0
        fi

        previous_published="${published}"

        log "Published=${published:-?}, consumed=${consumed:-?}, synchronized=${synchronized:-?}"

        sleep 1
    done

    die "Market data convergence timeout"
}

# ============================================================
# Final correctness validation
# ============================================================

validate_results() {
    local feed_line
    local engine_line
    local gateway_line

    local published
    local consumed
    local accepted
    local trades
    local expected_orders
    local expected_symbols

    feed_line="$(latest_line "${PLANCK_LOG}" "stats feed ")"
    engine_line="$(latest_line "${PLANCK_LOG}" "stats engine ")"
    gateway_line="$(latest_line "${PLANCK_LOG}" "stats gateway ")"

    published="$(extract_field "${feed_line}" messages)"
    consumed="$(summary_value "Events consumed")"

    accepted="$(extract_field "${engine_line}" accepted)"
    trades="$(extract_field "${engine_line}" trades)"

    expected_orders=$(( (LOADGEN_ORDERS + LOADGEN_WARMUP) * LOADGEN_SESSIONS ))

    expected_symbols="${MARKET_SYMBOLS}"

    log "Validating final trading session"

    assert_positive "Planck published events" "${published}"
    assert_positive "Planck executed trades" "${trades}"

    assert_equal "Accepted new orders" \
        "${expected_orders}" "${accepted}"

    assert_equal "Consumed events" \
        "${published}" "${consumed}"

    assert_equal "Next upstream sequence" \
        "$((published + 1))" \
        "$(summary_value "Next upstream sequence")"

    assert_equal "Publication watermark" \
        "${published}" \
        "$(summary_value "Publication watermark")"

    assert_equal "Maxwell synchronization" \
        "true" "$(summary_value "Synchronized")"

    assert_equal "Maxwell book consistency" \
        "true" "$(summary_value "Books consistent")"

    assert_equal "Registered instruments" \
        "${expected_symbols}" \
        "$(summary_value "Instruments")"

    assert_equal "Planck resting orders" \
        "0" "$(extract_field "${engine_line}" resting)"

    assert_equal "Maxwell resting orders" \
        "0" "$(summary_value "Resting orders")"

    assert_equal "Duplicate events" \
        "0" "$(summary_value "Duplicate events")"

    assert_equal "Buffered events" \
        "0" "$(summary_value "Buffered events")"

    assert_equal "Blocked events" \
        "0" "$(summary_value "Blocked events")"

    assert_equal "Rejected datagrams" \
        "0" "$(summary_value "Rejected datagrams")"

    assert_equal "Foreign datagrams" \
        "0" "$(summary_value "Foreign datagrams")"

    assert_equal "Feed send failures" \
        "0" "$(extract_field "${feed_line}" send_failures)"

    assert_equal "Gateway protocol errors" \
        "0" "$(extract_field "${gateway_line}" protocol_errors)"

    assert_equal "Gateway unsent reports" \
        "0" "$(extract_field "${gateway_line}" unsent)"

    assert_equal "Gateway active sessions" \
        "0" "$(extract_field "${gateway_line}" sessions)"

    assert_equal "Maxwell stop reason" \
        "stop requested" "$(summary_value "Stop reason")"

    assert_equal "Planck exit code" \
        "0" "$(container_exit_code planck)"

    assert_equal "Maxwell exit code" \
        "0" "$(container_exit_code maxwell)"

    log "Retransmission requests: $(summary_value "Retransmission requests")"
}

# ============================================================
# Configuration
# ============================================================

load_configuration() {
    local compose_environment

    compose_environment="$(
        "${COMPOSE[@]}" config --environment
    )"

    LOADGEN_ORDERS="$(
        extract_field "${compose_environment}" LOADGEN_ORDERS
    )"

    LOADGEN_WARMUP="$(
        extract_field "${compose_environment}" LOADGEN_WARMUP
    )"

    LOADGEN_SESSIONS="$(
        extract_field "${compose_environment}" LOADGEN_SESSIONS
    )"

    MARKET_SYMBOLS="$(
        extract_field "${compose_environment}" MARKET_SYMBOLS
    )"

    LOADGEN_ORDERS="${LOADGEN_ORDERS:-20000}"
    LOADGEN_WARMUP="${LOADGEN_WARMUP:-1000}"
    LOADGEN_SESSIONS="${LOADGEN_SESSIONS:-1}"
    MARKET_SYMBOLS="${MARKET_SYMBOLS:-8}"

    [[ "${LOADGEN_ORDERS}" =~ ^[1-9][0-9]*$ ]] ||
        die "Invalid LOADGEN_ORDERS"

    [[ "${LOADGEN_WARMUP}" =~ ^(0|[1-9][0-9]*)$ ]] ||
        die "Invalid LOADGEN_WARMUP"

    [[ "${LOADGEN_SESSIONS}" =~ ^[1-9][0-9]*$ ]] ||
        die "Invalid LOADGEN_SESSIONS"

    [[ "${MARKET_SYMBOLS}" =~ ^[1-9][0-9]*$ ]] ||
        die "Invalid MARKET_SYMBOLS"
}

# ============================================================
# Main
# ============================================================

main() {
    require_command docker
    require_command awk
    require_command grep
    require_command timeout

    docker info >/dev/null 2>&1 ||
        die "Docker daemon is unavailable"

    "${COMPOSE[@]}" config --quiet

    [[ -z "$("${COMPOSE[@]}" ps -a -q)" ]] ||
        die "Existing Faraday containers found; run docker compose down first"

    load_configuration

    mkdir -p "${ARTIFACT_DIR}"

    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    "${COMPOSE[@]}" config \
        >"${ARTIFACT_DIR}/compose.resolved.yaml"

    log "Starting Faraday smoke test"

    STACK_OWNED=1

    # Start the consumer before the producer.
    "${COMPOSE[@]}" up -d maxwell

    wait_for_log \
        maxwell \
        '^Maxwell server listening on '

    "${COMPOSE[@]}" up -d planck

    wait_for_log planck '^ready$'

    run_loadgen

    wait_for_convergence

    log "Stopping Maxwell"

    "${COMPOSE[@]}" stop \
        -t "${SHUTDOWN_TIMEOUT}" maxwell

    log "Stopping Planck"

    "${COMPOSE[@]}" stop \
        -t "${SHUTDOWN_TIMEOUT}" planck

    collect_logs

    validate_results

    log "All integration assertions passed"
}

main "$@"
