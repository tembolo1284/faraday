#!/usr/bin/env bash
# Independently verify nonempty books recovered through TCP snapshots.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=scripts/lib/compose.sh
source "${SCRIPT_DIR}/lib/compose.sh"
# shellcheck source=scripts/lib/assertions.sh
source "${SCRIPT_DIR}/lib/assertions.sh"
# shellcheck source=scripts/lib/workload.sh
source "${SCRIPT_DIR}/lib/workload.sh"

client_pid=''

HISTORICAL_ORDERS=100000
HISTORICAL_CLIENT_ID=1000
BOOK_CLIENT_ID=2000
BOOK_ORDERS=9
BOOK_TRADES=2
BOOK_RESTING=5

book_cleanup() {
    local rc=$?

    trap - EXIT
    trap '' INT TERM
    set +e

    # Preserve resting orders until matching has stopped.
    if (( STACK_OWNED == 1 )); then
        "${COMPOSE[@]}" stop -t "${SHUTDOWN_TIMEOUT}" maxwell \
            >"${ARTIFACT_DIR}/book-shutdown.log" 2>&1

        "${COMPOSE[@]}" stop -t "${SHUTDOWN_TIMEOUT}" planck \
            >>"${ARTIFACT_DIR}/book-shutdown.log" 2>&1
    fi

    if [[ -n "${client_pid}" ]]; then
        kill "${client_pid}" 2>/dev/null || true
        wait "${client_pid}" 2>/dev/null || true
    fi

    (exit "${rc}")
    cleanup
}

configure_book_exports() {
    COMPOSE=(
        docker compose
        -f "${ROOT_DIR}/compose.yaml"
        -f "${ROOT_DIR}/compose.recovery.yaml"
    )

    "${COMPOSE[@]}" config --quiet
    "${COMPOSE[@]}" config --format json \
        >"${ARTIFACT_DIR}/recovery-base.json"

    # Preserve the resolved TCP recovery commands and append
    # the existing book export options.
    python3 - "${ARTIFACT_DIR}" <<'PY'
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
base = json.loads((root / "recovery-base.json").read_text())
services = {}

required_flags = {
    "planck": "--recovery",
    "maxwell": "--tcp-recovery",
}

for name, required_flag in required_flags.items():
    command = base["services"][name]["command"]

    if not isinstance(command, list):
        raise SystemExit(f"Unexpected command format for {name}")

    if required_flag not in command:
        raise SystemExit(f"Missing TCP recovery flag for {name}")

    if "--book-export" in command:
        raise SystemExit(f"Book export already configured for {name}")

    services[name] = {
        "command": command + [
            "--book-export",
            f"/var/lib/{name}/book.csv",
        ]
    }

(root / "book.override.json").write_text(
    json.dumps({"services": services}, indent=2)
)
PY

    COMPOSE+=(
        -f "${ARTIFACT_DIR}/book.override.json"
    )

    "${COMPOSE[@]}" config --quiet

    "${COMPOSE[@]}" config \
        >"${ARTIFACT_DIR}/compose.resolved.yaml"

    COMPOSE_ENVIRONMENT="$(
        "${COMPOSE[@]}" config --environment
    )"
}

ensure_client_connected() {
    [[ -n "${client_pid}" ]] ||
        die 'Book workload client was not started'

    kill -0 "${client_pid}" 2>/dev/null ||
        die 'Book workload client disconnected; inspect workload.log'
}

wait_for_boundary() {
    local phase="$1"
    local expected_orders="$2"
    local expected_resting="$3"
    local expected_sessions="$4"
    local checkpoint="${5:-0}"

    local deadline=$((SECONDS + RECOVERY_TIMEOUT))
    local stable=0
    local previous=''
    local published accepted resting sessions mirrored
    local next consumed synchronized

    while (( SECONDS < deadline )); do
        ensure_running planck

        if [[ "${phase}" != historical ]]; then
            ensure_client_connected
        fi

        if [[ "${phase}" == recovered ]]; then
            ensure_running maxwell
        elif container_running maxwell; then
            die 'Maxwell must remain offline before snapshot recovery'
        fi

        collect_logs

        published="$(planck_feed_stat messages || true)"
        accepted="$(planck_engine_stat accepted || true)"
        resting="$(planck_engine_stat resting || true)"
        sessions="$(planck_gateway_stat sessions || true)"
        mirrored="$(planck_stat recovery messages || true)"

        if [[ "${published}" =~ ^[1-9][0-9]*$ &&
              "${accepted}" == "${expected_orders}" &&
              "${resting}" == "${expected_resting}" &&
              "${sessions}" == "${expected_sessions}" &&
              "${mirrored}" == "${published}" ]]; then

            if [[ "${phase}" == recovered ]]; then
                next="$(maxwell_status_stat next_expected || true)"
                consumed="$(maxwell_status_stat events || true)"
                synchronized="$(maxwell_status_stat synchronized || true)"

                if [[ "${published}" != "${checkpoint}" ||
                      "${next}" != "$((checkpoint + 1))" ||
                      "${consumed}" != 0 ||
                      "${synchronized}" != true ||
                      "$(planck_stat recovery made)" != 1 ||
                      "$(maxwell_status_stat duplicates)" != 0 ||
                      "$(maxwell_status_stat retransmit_requests)" != 0 ]]; then

                    stable=0
                    previous=''
                    sleep 1
                    continue
                fi
            fi

            if [[ "${published}" == "${previous}" ]]; then
                stable=$((stable + 1))
            else
                stable=1
            fi

            previous="${published}"

            log "${phase}: accepted=${accepted} published=${published} resting=${resting} stable=${stable}"

            if (( stable >= 3 )); then
                CONVERGED_EVENTS="${published}"
                return 0
            fi
        else
            stable=0
            previous=''
        fi

        sleep 1
    done

    die "Convergence timed out: ${phase}"
}

start_book_workload() {
    local hold_seconds

    hold_seconds=$((2 * RECOVERY_TIMEOUT +
                    2 * STARTUP_TIMEOUT +
                    2 * SHUTDOWN_TIMEOUT +
                    60))

    log 'Establishing deterministic nonempty order books'

    # Create the log before starting the background process.
    # This prevents a race between grep and shell redirection.
    : >"${ARTIFACT_DIR}/workload.log"

    python3 -u scripts/book-workload.py \
        --host "$(compose_env PLANCK_IP 172.28.0.10)" \
        --port "$(compose_env PLANCK_ORDER_PORT 9000)" \
        --client-id "${BOOK_CLIENT_ID}" \
        --expected "${ARTIFACT_DIR}/expected.csv" \
        --hold-seconds "${hold_seconds}" \
        >"${ARTIFACT_DIR}/workload.log" 2>&1 &

    client_pid=$!

    local deadline=$((SECONDS + STARTUP_TIMEOUT))

    while ! grep -q \
        '^WORKLOAD_READY resting=5 accepted=9$' \
        "${ARTIFACT_DIR}/workload.log"; do

        ensure_client_connected

        (( SECONDS < deadline )) ||
            die 'Book workload readiness timeout'

        sleep 1
    done

    [[ -s "${ARTIFACT_DIR}/expected.csv" ]] ||
        die 'Expected order book was not created'

    log 'Book workload ready: five resting orders'
}

wait_for_client_shutdown() {
    local client_rc=0
    local last_line
    local expected_reset

    expected_reset='ConnectionResetError: [Errno 104] Connection reset by peer'

    [[ -n "${client_pid}" ]] ||
        die 'Book workload client was not started'

    wait "${client_pid}" || client_rc=$?
    client_pid=''

    if (( client_rc == 0 )); then
        log 'Book client observed clean venue connection closure'
        return 0
    fi

    last_line="$(tail -n 1 "${ARTIFACT_DIR}/workload.log")"

    # Accept the expected TCP reset only after successful
    # venue shutdown and completion of the deterministic workload.
    #
    # All subsequent application integrity assertions and
    # independent book comparisons remain mandatory.
    if [[ "${client_rc}" == 1 ]] &&
       ! container_running planck &&
       [[ "$(container_exit_code planck)" == 0 ]] &&
       grep -q '^WORKLOAD_READY resting=5 accepted=9$' \
           "${ARTIFACT_DIR}/workload.log" &&
       [[ "${last_line}" == "${expected_reset}" ]]; then

        log 'Book client observed TCP reset during venue shutdown'
        return 0
    fi

    die "Unexpected book workload exit: ${client_rc}; inspect workload.log"
}

assert_tcp_recovery() {
    local key

    for key in \
        refused \
        rejected \
        protocol_errors \
        timeouts \
        overruns \
        streams_lost \
        tee_dropped \
        replays \
        replayed; do

        assert_equal \
            "TCP recovery ${key}" \
            0 \
            "$(planck_stat recovery "${key}")"
    done

    for key in connections snapshots made; do
        assert_equal \
            "TCP recovery ${key}" \
            1 \
            "$(planck_stat recovery "${key}")"
    done

    # The previously verified empty snapshot response was 40 bytes.
    # A nonempty snapshot must contain additional order data.
    assert_at_least \
        'Nonempty TCP snapshot response bytes' \
        41 \
        "$(planck_stat recovery bytes)"

    assert_equal \
        'Recovery mirror events' \
        "$(planck_feed_stat messages)" \
        "$(planck_stat recovery messages)"

    for key in retransmit_requests retransmitted refused; do
        assert_equal \
            "UDP ${key}" \
            0 \
            "$(planck_feed_stat "${key}")"
    done
}

verify_exported_books() {
    local service

    for service in planck maxwell; do
        docker cp \
            "$(container_id "${service}"):/var/lib/${service}/book.csv" \
            "${ARTIFACT_DIR}/${service}.csv"

        [[ -s "${ARTIFACT_DIR}/${service}.csv" ]] ||
            die "Missing or empty ${service} book export"
    done

    for service in planck maxwell; do
        log "Comparing expected book against ${service}"

        python3 scripts/book-verify.py \
            "${ARTIFACT_DIR}/expected.csv" \
            "${ARTIFACT_DIR}/${service}.csv" |
            tee "${ARTIFACT_DIR}/verify-${service}.log"
    done

    log 'Comparing Planck and recovered Maxwell books'

    python3 scripts/book-verify.py \
        "${ARTIFACT_DIR}/planck.csv" \
        "${ARTIFACT_DIR}/maxwell.csv" |
        tee "${ARTIFACT_DIR}/verify-pair.log"
}

main() {
    init_test tcp-recovery-book

    require_command python3
    require_command tail

    [[ -f scripts/book-workload.py &&
       -f scripts/book-verify.py &&
       -f compose.recovery.yaml ]] ||
        die 'Missing book workload, verifier or recovery configuration'

    assert_equal \
        'Planck shards' \
        1 \
        "$(compose_env PLANCK_SHARDS 1)"

    assert_at_least \
        'Market instruments' \
        2 \
        "${MARKET_SYMBOLS}"

    assert_equal \
        'Market band low' \
        0 \
        "${MARKET_BAND_LOW}"

    assert_at_least \
        'Market band ticks' \
        20006 \
        "${MARKET_BAND_TICKS}"

    configure_book_exports

    trap book_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    claim_stack
    start_planck

    local historical_events historical_trades
    local checkpoint book_events total_orders total_trades
    local snapshot_bytes key

    # ========================================================
    # Phase 1: exhaust UDP history while Maxwell is offline.
    # ========================================================

    run_loadgen \
        historical \
        "${HISTORICAL_ORDERS}" \
        0 \
        1 \
        32 \
        "${HISTORICAL_CLIENT_ID}"

    wait_for_boundary \
        historical \
        "${HISTORICAL_ORDERS}" \
        0 \
        0

    historical_events="${CONVERGED_EVENTS}"
    historical_trades="$(planck_engine_stat trades)"

    assert_at_least \
        'History exceeds UDP capacity' \
        "$((HISTORY_CAPACITY + 1))" \
        "${historical_events}"

    assert_at_least \
        'History exceeds Maxwell large-gap threshold' \
        100001 \
        "${historical_events}"

    assert_positive \
        'Historical trades' \
        "${historical_trades}"

    cp "${PLANCK_LOG}" \
        "${ARTIFACT_DIR}/planck-historical.log"

    # ========================================================
    # Phase 2: establish a nonempty authoritative order book.
    # ========================================================

    start_book_workload

    total_orders=$((HISTORICAL_ORDERS + BOOK_ORDERS))
    total_trades=$((historical_trades + BOOK_TRADES))

    wait_for_boundary \
        nonempty \
        "${total_orders}" \
        "${BOOK_RESTING}" \
        1

    checkpoint="${CONVERGED_EVENTS}"
    book_events=$((checkpoint - historical_events))

    assert_equal \
        'Deterministic book workload events' \
        10 \
        "${book_events}"

    assert_equal \
        'Total executed trades' \
        "${total_trades}" \
        "$(planck_engine_stat trades)"

    assert_equal \
        'Pre-recovery resting orders' \
        "${BOOK_RESTING}" \
        "$(planck_engine_stat resting)"

    assert_equal \
        'Snapshots before Maxwell startup' \
        0 \
        "$(planck_stat recovery made)"

    cp "${PLANCK_LOG}" \
        "${ARTIFACT_DIR}/planck-before-recovery.log"

    log "Nonempty snapshot checkpoint: ${checkpoint}"

    # ========================================================
    # Phase 3: recover the nonempty book through TCP.
    # ========================================================

    ensure_client_connected
    start_maxwell

    wait_for_boundary \
        recovered \
        "${total_orders}" \
        "${BOOK_RESTING}" \
        1 \
        "${checkpoint}"

    assert_tcp_recovery

    snapshot_bytes="$(planck_stat recovery bytes)"

    assert_equal \
        'Snapshot upstream cursor' \
        "$((checkpoint + 1))" \
        "$(maxwell_status_stat next_expected)"

    assert_equal \
        'Individually consumed historical events' \
        0 \
        "$(maxwell_status_stat events)"

    assert_equal \
        'Maxwell synchronized after snapshot' \
        true \
        "$(maxwell_status_stat synchronized)"

    cp "${PLANCK_LOG}" \
        "${ARTIFACT_DIR}/planck-after-recovery.log"

    cp "${MAXWELL_LOG}" \
        "${ARTIFACT_DIR}/maxwell-after-recovery.log"

    # ========================================================
    # Phase 4: freeze and export the actual books.
    # ========================================================

    ensure_client_connected

    stop_service maxwell

    ensure_client_connected

    stop_service planck

    wait_for_client_shutdown

    collect_logs

    assert_clean_shutdown

    assert_equal \
        'Planck accepted orders' \
        "${total_orders}" \
        "$(planck_engine_stat accepted)"

    assert_equal \
        'Planck executed trades' \
        "${total_trades}" \
        "$(planck_engine_stat trades)"

    assert_equal \
        'Planck resting orders' \
        "${BOOK_RESTING}" \
        "$(planck_engine_stat resting)"

    assert_equal \
        'Planck disconnect cancellations' \
        0 \
        "$(planck_engine_stat disconnect_cancels)"

    assert_equal \
        'Planck engine stalls' \
        0 \
        "$(planck_engine_stat stalls)"

    assert_equal \
        'Gateway protocol errors' \
        0 \
        "$(planck_gateway_stat protocol_errors)"

    assert_equal \
        'Gateway unsent reports' \
        0 \
        "$(planck_gateway_stat unsent)"

    assert_equal \
        'Final Planck published events' \
        "${checkpoint}" \
        "$(planck_feed_stat messages)"

    assert_tcp_recovery

    # ========================================================
    # Phase 5: validate Maxwell's final recovery state.
    # ========================================================

    assert_equal \
        'Maxwell next upstream sequence' \
        "$((checkpoint + 1))" \
        "$(summary_value 'Next upstream sequence')"

    assert_equal \
        'Maxwell resting orders' \
        "${BOOK_RESTING}" \
        "$(summary_value 'Resting orders')"

    assert_equal \
        'Maxwell instruments' \
        "${MARKET_SYMBOLS}" \
        "$(summary_value 'Instruments')"

    assert_equal \
        'Maxwell synchronized' \
        true \
        "$(summary_value 'Synchronized')"

    assert_equal \
        'Maxwell books consistent' \
        true \
        "$(summary_value 'Books consistent')"

    assert_equal \
        'Maxwell resynchronizations' \
        1 \
        "$(summary_value 'Resynchronizations')"

    for key in \
        'Events consumed' \
        'Publication watermark' \
        'Duplicate events' \
        'Buffered events' \
        'Blocked events' \
        'Rejected datagrams' \
        'Foreign datagrams' \
        'Retransmission requests'; do

        assert_equal \
            "Maxwell ${key}" \
            0 \
            "$(summary_value "${key}")"
    done

    # ========================================================
    # Phase 6: independently verify actual order book contents.
    # ========================================================

    verify_exported_books

    report_diagnostics

    # ========================================================
    # Phase 7: preserve machine-readable results.
    # ========================================================

    {
        printf 'historical_orders=%s\n' "${HISTORICAL_ORDERS}"
        printf 'historical_events=%s\n' "${historical_events}"
        printf 'historical_trades=%s\n' "${historical_trades}"
        printf 'book_workload_orders=%s\n' "${BOOK_ORDERS}"
        printf 'book_workload_events=%s\n' "${book_events}"
        printf 'book_workload_trades=%s\n' "${BOOK_TRADES}"
        printf 'total_orders=%s\n' "${total_orders}"
        printf 'total_trades=%s\n' "${total_trades}"
        printf 'snapshot_checkpoint=%s\n' "${checkpoint}"
        printf 'snapshot_bytes=%s\n' "${snapshot_bytes}"
        printf 'resting_orders=%s\n' "${BOOK_RESTING}"
        printf 'next_upstream_sequence=%s\n' "$((checkpoint + 1))"
        printf 'publication_watermark=0\n'
        printf 'snapshots=1\n'
        printf 'resynchronizations=1\n'
        printf 'expected_planck_match=true\n'
        printf 'expected_maxwell_match=true\n'
        printf 'planck_maxwell_match=true\n'
        printf 'result=passed\n'
    } >"${ARTIFACT_DIR}/results.env"

    log 'All nonempty TCP snapshot recovery assertions passed'
}

main "$@"
