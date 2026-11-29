#!/usr/bin/env bash

set -Eeuo pipefail

# ============================================================
# Faraday end-to-end market data recovery test
# ============================================================

ROOT_DIR="$(
    cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &&
    pwd
)"
readonly ROOT_DIR

cd "${ROOT_DIR}"

RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
readonly RUN_ID

readonly ARTIFACT_DIR="${ROOT_DIR}/artifacts/recovery/${RUN_ID}"

readonly PLANCK_LOG="${ARTIFACT_DIR}/planck.log"
readonly MAXWELL_LOG="${ARTIFACT_DIR}/maxwell.log"
readonly LOADGEN_LOG="${ARTIFACT_DIR}/loadgen.log"

readonly STARTUP_TIMEOUT="${STARTUP_TIMEOUT_SECONDS:-30}"
readonly CONVERGENCE_TIMEOUT="${CONVERGENCE_TIMEOUT_SECONDS:-30}"
readonly RECOVERY_TIMEOUT="${RECOVERY_TIMEOUT_SECONDS:-120}"
readonly SHUTDOWN_TIMEOUT="${SHUTDOWN_TIMEOUT_SECONDS:-15}"
readonly LOADGEN_TIMEOUT="${LOADGEN_TIMEOUT_SECONDS:-120}"

readonly HISTORY_CAPACITY=65536

COMPOSE=(docker compose)

STACK_OWNED=0
EXPECTED_EVENTS=0
EXPECTED_ORDERS=0
EXPECTED_SYMBOLS=0

# ============================================================
# Logging and assertions
# ============================================================

log() {
    printf '[faraday:recovery] %s\n' "$*"
}

die() {
    printf '[faraday:recovery] ERROR: %s\n' "$*" >&2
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
# Configuration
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

load_configuration() {
    local environment
    local orders
    local warmup
    local sessions
    local symbols

    environment="$(
        "${COMPOSE[@]}" config --environment
    )"

    orders="$(extract_field "${environment}" LOADGEN_ORDERS)"
    warmup="$(extract_field "${environment}" LOADGEN_WARMUP)"
    sessions="$(extract_field "${environment}" LOADGEN_SESSIONS)"
    symbols="$(extract_field "${environment}" MARKET_SYMBOLS)"

    orders="${orders:-20000}"
    warmup="${warmup:-1000}"
    sessions="${sessions:-1}"
    symbols="${symbols:-8}"

    [[ "${orders}" =~ ^[1-9][0-9]*$ ]] ||
        die "Invalid LOADGEN_ORDERS"

    [[ "${warmup}" =~ ^(0|[1-9][0-9]*)$ ]] ||
        die "Invalid LOADGEN_WARMUP"

    [[ "${sessions}" == "1" ]] ||
        die "Recovery test currently requires one loadgen session"

    [[ "${symbols}" =~ ^[1-9][0-9]*$ ]] ||
        die "Invalid MARKET_SYMBOLS"

    EXPECTED_ORDERS=$((orders + warmup))
    EXPECTED_SYMBOLS="${symbols}"

    log "Expected accepted orders: ${EXPECTED_ORDERS}"
    log "Expected instruments: ${EXPECTED_SYMBOLS}"
    log "Planck history capacity: ${HISTORY_CAPACITY}"
}

# ============================================================
# Artifact collection and cleanup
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

        "${COMPOSE[@]}" --profile tools down \
            --remove-orphans \
            >"${ARTIFACT_DIR}/cleanup.log" 2>&1

        local cleanup_rc=$?

        if (( cleanup_rc != 0 && rc == 0 )); then
            rc=1
        fi
    fi

    if (( rc == 0 )); then
        log "RECOVERY TEST PASSED"
    else
        log "RECOVERY TEST FAILED (exit=${rc})"
    fi

    log "Artifacts: ${ARTIFACT_DIR}"

    exit "${rc}"
}

# ============================================================
# Container lifecycle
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
    container_running "$1" ||
        die "$1 is not running"
}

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
# Trading workload
# ============================================================

run_loadgen() {
    local rc=0

    log "Starting trading workload with Maxwell offline"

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

    log "Trading workload completed"
}

# ============================================================
# Producer convergence
# ============================================================

wait_for_producer() {
    local deadline=$((SECONDS + CONVERGENCE_TIMEOUT))

    local feed_line
    local engine_line
    local gateway_line

    local published
    local accepted
    local resting
    local sessions

    local previous_published=""
    local stable_samples=0

    log "Waiting for Planck to finish publishing"

    while (( SECONDS < deadline )); do
        ensure_running planck

        if container_running maxwell; then
            die "Maxwell started before the recovery phase"
        fi

        collect_logs

        feed_line="$(latest_line "${PLANCK_LOG}" "stats feed ")"
        engine_line="$(latest_line "${PLANCK_LOG}" "stats engine ")"
        gateway_line="$(latest_line "${PLANCK_LOG}" "stats gateway ")"

        published="$(extract_field "${feed_line}" messages)"
        accepted="$(extract_field "${engine_line}" accepted)"
        resting="$(extract_field "${engine_line}" resting)"
        sessions="$(extract_field "${gateway_line}" sessions)"

        if [[ "${published}" =~ ^[0-9]+$ ]] &&
           (( published > 0 )) &&
           [[ "${accepted}" == "${EXPECTED_ORDERS}" ]] &&
           [[ "${resting}" == "0" ]] &&
           [[ "${sessions}" == "0" ]]; then

            if (( published > HISTORY_CAPACITY )); then
                die "Published events exceed retransmission history capacity"
            fi

            if [[ "${published}" == "${previous_published}" ]]; then
                stable_samples=$((stable_samples + 1))
            else
                stable_samples=1
            fi

            if (( stable_samples >= 3 )); then
                EXPECTED_EVENTS="${published}"

                log "Planck converged at ${EXPECTED_EVENTS} events"
                log "All expected events fit within retransmission history"

                printf '%s\n' "${EXPECTED_EVENTS}" \
                    >"${ARTIFACT_DIR}/expected-events.txt"

                return 0
            fi
        else
            stable_samples=0
        fi

        previous_published="${published}"

        log "Published=${published:-?}, accepted=${accepted:-?}, resting=${resting:-?}"

        sleep 1
    done

    die "Producer convergence timeout"
}

# ============================================================
# Market data recovery
# ============================================================

wait_for_recovery() {
    local deadline=$((SECONDS + RECOVERY_TIMEOUT))

    local feed_line
    local status_line

    local published
    local consumed
    local next_expected
    local synchronized

    local requests
    local retransmitted
    local refused
    local maxwell_requests

    local stable_samples=0

    log "Waiting for Maxwell to recover missing market data"

    while (( SECONDS < deadline )); do
        ensure_running planck
        ensure_running maxwell

        collect_logs

        feed_line="$(latest_line "${PLANCK_LOG}" "stats feed ")"
        status_line="$(latest_line "${MAXWELL_LOG}" "status ")"

        published="$(extract_field "${feed_line}" messages)"
        requests="$(extract_field "${feed_line}" retransmit_requests)"
        retransmitted="$(extract_field "${feed_line}" retransmitted)"
        refused="$(extract_field "${feed_line}" refused)"

        consumed="$(extract_field "${status_line}" events)"
        next_expected="$(extract_field "${status_line}" next_expected)"
        synchronized="$(extract_field "${status_line}" synchronized)"
        maxwell_requests="$(extract_field "${status_line}" retransmit_requests)"

        if [[ "${refused}" =~ ^[0-9]+$ ]] &&
           (( refused > 0 )); then
            die "Planck refused a retransmission request"
        fi

        if [[ "${published}" =~ ^[0-9]+$ ]] &&
           (( published != EXPECTED_EVENTS )); then
            die "Producer event count changed during recovery"
        fi

        if [[ "${requests}" =~ ^[0-9]+$ ]] &&
           [[ "${retransmitted}" =~ ^[0-9]+$ ]] &&
           [[ "${maxwell_requests}" =~ ^[0-9]+$ ]] &&
           (( requests > 0 )) &&
           (( retransmitted > 0 )) &&
           (( maxwell_requests > 0 )) &&
           [[ "${consumed}" == "${EXPECTED_EVENTS}" ]] &&
           [[ "${next_expected}" == "$((EXPECTED_EVENTS + 1))" ]] &&
           [[ "${synchronized}" == "true" ]]; then

            stable_samples=$((stable_samples + 1))

            if (( stable_samples >= 3 )); then
                log "Recovery converged at ${EXPECTED_EVENTS} events"
                return 0
            fi
        else
            stable_samples=0
        fi

        log "Consumed=${consumed:-?}/${EXPECTED_EVENTS}, requests=${requests:-?}, retransmitted=${retransmitted:-?}, synchronized=${synchronized:-?}"

        sleep 1
    done

    die "Market data recovery timeout"
}

# ============================================================
# Final correctness validation
# ============================================================

validate_results() {
    local feed_line
    local engine_line
    local gateway_line

    feed_line="$(latest_line "${PLANCK_LOG}" "stats feed ")"
    engine_line="$(latest_line "${PLANCK_LOG}" "stats engine ")"
    gateway_line="$(latest_line "${PLANCK_LOG}" "stats gateway ")"

    log "Validating final recovery results"

    assert_positive "Planck executed trades" \
        "$(extract_field "${engine_line}" trades)"

    assert_equal "Accepted new orders" \
        "${EXPECTED_ORDERS}" \
        "$(extract_field "${engine_line}" accepted)"

    assert_equal "Planck published events" \
        "${EXPECTED_EVENTS}" \
        "$(extract_field "${feed_line}" messages)"

    # These assertions distinguish recovery from a normal smoke test.

    assert_positive "Maxwell retransmission requests" \
        "$(summary_value "Retransmission requests")"

    assert_positive "Planck received retransmission requests" \
        "$(extract_field "${feed_line}" retransmit_requests)"

    assert_positive "Planck retransmitted events" \
        "$(extract_field "${feed_line}" retransmitted)"

    assert_equal "Refused retransmission requests" \
        "0" "$(extract_field "${feed_line}" refused)"

    # Verify complete reconstruction.

    assert_equal "Consumed events" \
        "${EXPECTED_EVENTS}" \
        "$(summary_value "Events consumed")"

    assert_equal "Next upstream sequence" \
        "$((EXPECTED_EVENTS + 1))" \
        "$(summary_value "Next upstream sequence")"

    # Historical recovery reconstructs the books without
    # publishing recovered events to downstream subscribers.
    assert_equal "Recovery publication watermark" \
        "0" \
        "$(summary_value "Publication watermark")"

    assert_equal "Maxwell resynchronizations" \
        "1" "$(summary_value "Resynchronizations")"

    assert_equal "Maxwell synchronization" \
        "true" "$(summary_value "Synchronized")"

    assert_equal "Maxwell book consistency" \
        "true" "$(summary_value "Books consistent")"

    assert_equal "Registered instruments" \
        "${EXPECTED_SYMBOLS}" \
        "$(summary_value "Instruments")"

    assert_equal "Planck resting orders" \
        "0" "$(extract_field "${engine_line}" resting)"

    assert_equal "Maxwell resting orders" \
        "0" "$(summary_value "Resting orders")"

    assert_equal "Rejected datagrams" \
        "0" "$(summary_value "Rejected datagrams")"

    assert_equal "Foreign datagrams" \
        "0" "$(summary_value "Foreign datagrams")"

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

    # Recovery diagnostics. These counters may legitimately
    # differ from those observed during normal operation.

    log "Duplicate events: $(summary_value "Duplicate events")"
    log "Buffered events: $(summary_value "Buffered events")"
    log "Blocked events: $(summary_value "Blocked events")"
    log "Resynchronizations: $(summary_value "Resynchronizations")"
    log "Feed send failures: $(extract_field "${feed_line}" send_failures)"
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

    [[ -z "$("${COMPOSE[@]}" --profile tools ps -a -q)" ]] ||
        die "Existing Faraday containers found; run docker compose down first"

    load_configuration

    mkdir -p "${ARTIFACT_DIR}"

    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    "${COMPOSE[@]}" config \
        >"${ARTIFACT_DIR}/compose.resolved.yaml"

    log "Starting Faraday recovery test"

    STACK_OWNED=1

    # Phase 1: Start only the producer.

    log "Phase 1: Starting Planck without Maxwell"

    "${COMPOSE[@]}" up -d planck

    wait_for_log planck '^ready$'

    if container_running maxwell; then
        die "Maxwell must remain offline during the initial workload"
    fi

    # Phase 2: Generate events while the consumer is absent.

    log "Phase 2: Executing trading workload"

    run_loadgen

    wait_for_producer

    cp "${PLANCK_LOG}" \
        "${ARTIFACT_DIR}/planck-before-recovery.log"

    # Phase 3: Start the consumer with an empty market state.

    log "Phase 3: Starting Maxwell"

    "${COMPOSE[@]}" up -d maxwell

    wait_for_log \
        maxwell \
        '^Maxwell server listening on '

    # Phase 4: Recover all missing market data.

    log "Phase 4: Recovering ${EXPECTED_EVENTS} market data events"

    wait_for_recovery

    # Phase 5: Graceful shutdown.

    log "Phase 5: Stopping trading services"

    "${COMPOSE[@]}" stop \
        -t "${SHUTDOWN_TIMEOUT}" maxwell

    "${COMPOSE[@]}" stop \
        -t "${SHUTDOWN_TIMEOUT}" planck

    collect_logs

    # Phase 6: Validate recovered market state.

    log "Phase 6: Validating recovery"

    validate_results

    log "All recovery assertions passed"
}

main "$@"
