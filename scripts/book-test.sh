#!/usr/bin/env bash
# Compare nonempty books at a quiescent, connected-client boundary.
set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=scripts/lib/compose.sh
source "${SCRIPT_DIR}/lib/compose.sh"
# shellcheck source=scripts/lib/assertions.sh
source "${SCRIPT_DIR}/lib/assertions.sh"

client_pid=''
book_cleanup() {
    local rc=$?
    trap - EXIT
    set +e
    # Keep the client connected until matching has stopped, even on failure.
    if (( STACK_OWNED == 1 )); then
        "${COMPOSE[@]}" stop -t "${SHUTDOWN_TIMEOUT}" maxwell planck \
            >"${ARTIFACT_DIR}/book-shutdown.log" 2>&1
    fi
    if [[ -n "${client_pid}" ]]; then
        kill "${client_pid}" 2>/dev/null || true
        wait "${client_pid}" 2>/dev/null || true
    fi
    (exit "${rc}")
    cleanup
}

init_test book
require_command python3
[[ -f scripts/book-workload.py && -f scripts/book-verify.py ]] ||
    die 'Missing book workload or verifier'
assert_equal 'shards' 1 "$(compose_env PLANCK_SHARDS 1)"
assert_at_least 'symbols' 2 "${MARKET_SYMBOLS}"
assert_equal 'band low' 0 "${MARKET_BAND_LOW}"
assert_at_least 'band ticks' 20006 "${MARKET_BAND_TICKS}"

# Derive commands from the resolved base configuration, preserving all flags.
"${COMPOSE[@]}" config --format json >"${ARTIFACT_DIR}/base.json"
python3 - "${ARTIFACT_DIR}" "${FARADAY_BOOK_RECOVERY:-none}" \
    "$(compose_env PLANCK_IP 172.28.0.10)" \
    "$(compose_env PLANCK_RETRANSMIT_PORT 30000)" \
    "$(compose_env PLANCK_RECOVERY_PORT 30002)" <<'PY'
import json
import pathlib
import sys
root = pathlib.Path(sys.argv[1])
base = json.loads((root / 'base.json').read_text())
services = {}
for name in ('planck', 'maxwell'):
    command = base['services'][name]['command']
    if not isinstance(command, list) or '--book-export' in command:
        raise SystemExit(f'Unexpected command for {name}')
    if name == 'planck' and '--recovery' in command:
        raise SystemExit('Disable TCP recovery for this baseline test')
    if sys.argv[2] == 'tcp':
        planck_ip, udp_port, tcp_port = sys.argv[3:]
        if name == 'planck':
            command = command.copy()
            command[command.index('--retransmit') + 1] = f'127.0.0.1:{udp_port}'
            command += ['--recovery', f'0.0.0.0:{tcp_port}']
        else:
            command = command + ['--tcp-recovery', f'{planck_ip}:{tcp_port}']
    services[name] = {'command': command + ['--book-export', f'/var/lib/{name}/book.csv']}
(root / 'book.override.json').write_text(json.dumps({'services': services}, indent=2))
PY
COMPOSE=(docker compose -f "${ROOT_DIR}/compose.yaml" -f "${ARTIFACT_DIR}/book.override.json")
"${COMPOSE[@]}" config --quiet
"${COMPOSE[@]}" config >"${ARTIFACT_DIR}/compose.resolved.yaml"
trap book_cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
ferrumdesk_dir="${FARADAY_FERRUMDESK_DIR:-}"
expected_accepted=11
expected_trades=3
expected_resting=6

if [[ -n "${ferrumdesk_dir}" ]]; then
    require_command cargo
    [[ -f "${ferrumdesk_dir}/Cargo.toml" ]] || die 'Ferrumdesk Cargo.toml not found'
    cargo test --manifest-path "${ferrumdesk_dir}/Cargo.toml" \
        -p fd-portfolio --test planck_live --no-run \
        >"${ARTIFACT_DIR}/ferrumdesk-build.log" 2>&1 ||
        die 'Ferrumdesk build failed; inspect ferrumdesk-build.log'
    expected_accepted=2
    expected_trades=1
    expected_resting=1
fi

recovery_mode="${FARADAY_BOOK_RECOVERY:-none}"
case "${recovery_mode}" in
    none) ;;
    udp|tcp)
        [[ -n "${ferrumdesk_dir}" ]] ||
            die 'Recovery mode requires FARADAY_FERRUMDESK_DIR'
        ;;
    *) die 'FARADAY_BOOK_RECOVERY must be none, udp, or tcp' ;;
esac

claim_stack
if [[ "${recovery_mode}" != none ]]; then
    start_planck
else
    start_live_stack
fi

# Native Linux Docker bridge: host connects directly to the container IP.
: >"${ARTIFACT_DIR}/workload.log"
if [[ -n "${ferrumdesk_dir}" ]]; then
    PLANCK_TEST_ADDR="$(compose_env PLANCK_IP 172.28.0.10):$(compose_env PLANCK_ORDER_PORT 9000)" \
        PLANCK_TEST_READY_FILE="${ARTIFACT_DIR}/expected.csv" \
        cargo test --manifest-path "${ferrumdesk_dir}/Cargo.toml" \
            -p fd-portfolio --test planck_live -- --ignored --nocapture \
        >"${ARTIFACT_DIR}/workload.log" 2>&1 &
else
    python3 -u scripts/book-workload.py \
        --host "$(compose_env PLANCK_IP 172.28.0.10)" \
        --port "$(compose_env PLANCK_ORDER_PORT 9000)" \
        --two-client \
        --client-id "${LOADGEN_CLIENT_ID}" \
        --expected "${ARTIFACT_DIR}/expected.csv" \
        --hold-seconds "$((STARTUP_TIMEOUT + CONVERGENCE_TIMEOUT + 2 * SHUTDOWN_TIMEOUT + 60))" \
        >"${ARTIFACT_DIR}/workload.log" 2>&1 &
fi
client_pid=$!
deadline=$((SECONDS + STARTUP_TIMEOUT))
workload_ready() {
    if [[ -n "${ferrumdesk_dir}" ]]; then
        [[ -s "${ARTIFACT_DIR}/expected.csv" ]]
    else
        grep -qx "WORKLOAD_READY resting=${expected_resting} accepted=${expected_accepted}" \
            "${ARTIFACT_DIR}/workload.log"
    fi
}

while ! workload_ready; do
    kill -0 "${client_pid}" 2>/dev/null || die 'Workload exited before readiness; inspect workload.log'
    (( SECONDS < deadline )) || die 'Workload readiness timeout'
    sleep 1
done

if [[ "${recovery_mode}" != none ]]; then
    log 'Ferrumdesk workload complete; starting Maxwell to recover the missed feed'
    start_maxwell
fi

# No further trading commands are sent after readiness. Require stable
# producer and consumer counters across three observations.
deadline=$((SECONDS + CONVERGENCE_TIMEOUT))
stable=0
previous=0
while (( SECONDS < deadline )); do
    kill -0 "${client_pid}" 2>/dev/null || die 'Trading client disconnected'
    ensure_running planck
    ensure_running maxwell
    collect_logs
    published="$(planck_feed_stat messages || true)"
    accepted="$(planck_engine_stat accepted || true)"
    resting="$(planck_engine_stat resting || true)"
    consumed="$(maxwell_status_stat events || true)"
    next="$(maxwell_status_stat next_expected || true)"
    sync="$(maxwell_status_stat synchronized || true)"
    expected_consumed="${published}"
    if [[ "${recovery_mode}" == tcp ]]; then
        expected_consumed=0
    fi
    if [[ "${published}" =~ ^[1-9][0-9]*$ && "${accepted}" == "${expected_accepted}" && "${resting}" == "${expected_resting}" &&
          "${consumed}" == "${expected_consumed}" && "${next}" == "$((published + 1))" && "${sync}" == true ]]; then
        if [[ "${published}" == "${previous}" ]]; then
            stable=$((stable + 1))
        else
            stable=1
        fi
        previous="${published}"
        if (( stable >= 3 )); then break; fi
    else
        stable=0
    fi
    sleep 1
done
(( stable >= 3 )) || die 'Books did not converge at the nonempty boundary'
log "Quiescent boundary: ${published} events, ${expected_resting} resting order(s)"

# Maxwell first; Planck matching stops before gateway teardown.
stop_service maxwell
kill -0 "${client_pid}" 2>/dev/null || die 'Client disconnected before Planck shutdown'
stop_service planck
wait "${client_pid}" || die 'Workload did not observe clean connection closure'
client_pid=''
collect_logs
assert_clean_shutdown
assert_equal 'accepted orders' "${expected_accepted}" "$(planck_engine_stat accepted)"
assert_equal 'trades' "${expected_trades}" "$(planck_engine_stat trades)"
assert_equal 'Planck resting orders' "${expected_resting}" "$(planck_engine_stat resting)"
assert_equal 'disconnect cancellations' 0 "$(planck_engine_stat disconnect_cancels)"
assert_equal 'final published events' "${published}" "$(planck_feed_stat messages)"
assert_equal 'Maxwell events' "${expected_consumed}" "$(summary_value 'Events consumed')"
assert_equal 'Maxwell next sequence' "$((published + 1))" "$(summary_value 'Next upstream sequence')"
assert_equal 'Maxwell resting orders' "${expected_resting}" "$(summary_value 'Resting orders')"
assert_equal 'Maxwell synchronized' true "$(summary_value Synchronized)"
assert_equal 'Maxwell consistency' true "$(summary_value 'Books consistent')"
if [[ "${recovery_mode}" != none ]]; then
    # The late-start workload is recovered into the book without live publication.
    assert_equal 'Maxwell watermark after recovery' 0 "$(summary_value 'Publication watermark')"
else
    assert_equal 'Maxwell watermark' "${published}" "$(summary_value 'Publication watermark')"
fi
if [[ "${recovery_mode}" == udp ]]; then
    assert_positive 'Maxwell retransmission requests' "$(summary_value 'Retransmission requests')"
    assert_positive 'Planck retransmission requests' "$(planck_feed_stat retransmit_requests)"
    assert_positive 'Planck retransmitted events' "$(planck_feed_stat retransmitted)"
elif [[ "${recovery_mode}" == tcp ]]; then
    assert_positive 'Maxwell UDP requests before fallback' "$(summary_value 'Retransmission requests')"
    assert_equal 'Planck UDP requests received' 0 "$(planck_feed_stat retransmit_requests)"
    assert_equal 'Planck UDP events retransmitted' 0 "$(planck_feed_stat retransmitted)"
    assert_equal 'Planck TCP snapshots made' 1 "$(planck_stat recovery made)"
    assert_equal 'Maxwell snapshot resynchronizations' 1 "$(summary_value 'Resynchronizations')"
    assert_equal 'Planck TCP replays' 0 "$(planck_stat recovery replays)"
else
    assert_equal 'Maxwell retransmission requests' 0 "$(summary_value 'Retransmission requests')"
    assert_equal 'Planck retransmission requests' 0 "$(planck_feed_stat retransmit_requests)"
fi
assert_equal 'duplicate events' 0 "$(summary_value 'Duplicate events')"
assert_equal 'blocked events' 0 "$(summary_value 'Blocked events')"
assert_equal 'rejected datagrams' 0 "$(summary_value 'Rejected datagrams')"
assert_equal 'foreign datagrams' 0 "$(summary_value 'Foreign datagrams')"
for service in planck maxwell; do
    docker cp "$(container_id "${service}"):/var/lib/${service}/book.csv" "${ARTIFACT_DIR}/${service}.csv"
done
for service in planck maxwell; do
    python3 scripts/book-verify.py "${ARTIFACT_DIR}/expected.csv" "${ARTIFACT_DIR}/${service}.csv" | tee "${ARTIFACT_DIR}/verify-${service}.log"
done
python3 scripts/book-verify.py "${ARTIFACT_DIR}/planck.csv" "${ARTIFACT_DIR}/maxwell.csv" | tee "${ARTIFACT_DIR}/verify-pair.log"
printf 'accepted_orders=%s\nexecuted_trades=%s\nresting_orders=%s\npublished_events=%s\nresult=passed\n' \
    "${expected_accepted}" "${expected_trades}" "${expected_resting}" "${published}" >"${ARTIFACT_DIR}/results.env"

