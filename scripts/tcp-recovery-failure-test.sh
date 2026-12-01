#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2154
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

source "${SCRIPT_DIR}/lib/common.sh"
source "${SCRIPT_DIR}/lib/compose.sh"
source "${SCRIPT_DIR}/lib/assertions.sh"
source "${SCRIPT_DIR}/lib/workload.sh"

configure_stack() {
    COMPOSE=(docker compose -f compose.yaml -f compose.recovery.yaml)

    "${COMPOSE[@]}" config --quiet
    "${COMPOSE[@]}" config >"${ARTIFACT_DIR}/compose.resolved.yaml"
}

wait_producer() {
    local expected="$1"
    local deadline=$((SECONDS + CONVERGENCE_TIMEOUT))
    local published previous='' stable=0

    while (( SECONDS < deadline )); do
        ensure_running planck
        collect_service_log planck "$PLANCK_LOG"

        published="$(planck_feed_stat messages)"

        if [[ "$published" =~ ^[1-9][0-9]*$ &&
              "$(planck_engine_stat accepted)" == "$expected" &&
              "$(planck_engine_stat resting)" == 0 &&
              "$(planck_gateway_stat sessions)" == 0 &&
              "$(planck_stat recovery messages)" == "$published" ]]; then

            if [[ "$published" == "$previous" ]]; then
                stable=$((stable + 1))
            else
                stable=1
            fi

            previous="$published"

            if (( stable >= 3 )); then
                PRODUCED="$published"
                return 0
            fi
        else
            stable=0
            previous=''
        fi

        sleep 1
    done

    die 'Producer convergence timed out'
}

assert_producer() {
    local orders="$1" events="$2" key

    assert_equal 'Accepted orders' "$orders" \
        "$(planck_engine_stat accepted)"

    assert_equal 'Published events' "$events" \
        "$(planck_feed_stat messages)"

    assert_equal 'Recovery mirror events' "$events" \
        "$(planck_stat recovery messages)"

    assert_positive 'Trades' "$(planck_engine_stat trades)"

    for key in resting stalls; do
        assert_equal "Engine $key" 0 \
            "$(planck_engine_stat "$key")"
    done

    for key in sessions protocol_errors unsent; do
        assert_equal "Gateway $key" 0 \
            "$(planck_gateway_stat "$key")"
    done

    assert_equal 'Planck exit code' 0 \
        "$(container_exit_code planck)"
}

assert_recovery_clean() {
    local key

    for key in refused rejected protocol_errors timeouts \
        overruns streams_lost tee_dropped; do

        assert_equal "TCP $key" 0 \
            "$(planck_stat recovery "$key")"
    done
}

main() {
    init_test tcp-recovery-failure

    require_command python3

    configure_stack

    # Use Maxwell's own loopback on a port with no TCP listener.
    # Planck's real recovery service remains healthy and untouched.
    "${COMPOSE[@]}" config --format json >"$ARTIFACT_DIR/base.json"

    python3 - "$ARTIFACT_DIR" <<'PYCODE'
import json
import pathlib
import sys

p = pathlib.Path(sys.argv[1])

cmd = json.loads(
    (p / "base.json").read_text()
)["services"]["maxwell"]["command"]

cmd[cmd.index("--tcp-recovery") + 1] = "127.0.0.1:30002"

(p / "failure.json").write_text(
    json.dumps({
        "services": {
            "maxwell": {
                "command": cmd
            }
        }
    })
)
PYCODE

    COMPOSE+=(-f "$ARTIFACT_DIR/failure.json")

    "${COMPOSE[@]}" config --quiet
    "${COMPOSE[@]}" config >"$ARTIFACT_DIR/compose.resolved.yaml"

    install_cleanup_traps
    claim_stack

    start_planck

    # ========================================================
    # Phase 1: exhaust the UDP retransmission history.
    # ========================================================

    run_loadgen historical 100000 0 1 32 1000

    wait_producer 100000

    local checkpoint="$PRODUCED"
    local id state='' deadline started

    assert_at_least 'Oversized gap' 100001 "$checkpoint"

    assert_at_least 'Beyond UDP retention' \
        "$((HISTORY_CAPACITY + 1))" "$checkpoint"

    # ========================================================
    # Phase 2: start Maxwell with an unavailable TCP endpoint.
    # ========================================================

    started=$SECONDS

    start_service maxwell

    id="$(container_id maxwell)"
    deadline=$((started + RECOVERY_TIMEOUT))

    while (( SECONDS < deadline )); do
        ensure_running planck

        state="$(docker inspect --format '{{.State.Status}}' "$id")"

        [[ "$state" == exited ]] && break

        [[ "$state" == running ]] ||
            die "Unexpected Maxwell state: $state"

        sleep 1
    done

    assert_equal 'Maxwell terminal state' exited "$state"

    assert_equal 'Maxwell failure exit' 1 \
        "$(container_exit_code maxwell)"

    collect_logs

    grep -Fxq \
        'maxwell-server: required upstream recovery is unavailable' \
        "$MAXWELL_LOG" ||
        die 'Missing recovery-unavailable error'

    if grep -Eq \
        '^Stop reason:|^status .*synchronized=true .*next_expected=[2-9][0-9]*|^status .*synchronized=true .*next_expected=1[0-9]+' \
        "$MAXWELL_LOG"; then

        die 'Unexpected successful summary or advanced synchronized cursor'
    fi

    docker inspect "$id" >"$ARTIFACT_DIR/maxwell-inspect.json"

    local failure_seconds=$((SECONDS - started))

    # ========================================================
    # Phase 3: demonstrate continued producer availability.
    # ========================================================

    run_loadgen after-failure 20000 0 1 32 2000

    wait_producer 120000

    assert_at_least 'Producer advanced after failure' \
        "$((checkpoint + 1))" "$PRODUCED"

    stop_service planck

    collect_logs

    # ========================================================
    # Phase 4: validate final producer integrity.
    # ========================================================

    assert_producer 120000 "$PRODUCED"

    assert_recovery_clean

    assert_equal 'Real TCP connections' 0 \
        "$(planck_stat recovery connections)"

    assert_equal 'UDP requests' 0 \
        "$(planck_feed_stat retransmit_requests)"

    printf 'checkpoint=%s\nfinal_events=%s\nfailure_seconds=%s\nmaxwell_exit=1\nresult=passed\n' \
        "$checkpoint" \
        "$PRODUCED" \
        "$failure_seconds" \
        >"$ARTIFACT_DIR/results.env"
}

main "$@"
