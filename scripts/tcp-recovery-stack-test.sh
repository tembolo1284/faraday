#!/usr/bin/env bash
# Controlled snapshot/replay and independent book verification.
# shellcheck disable=SC1091,SC2154
set -Eeuo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"
source "${SCRIPT_DIR}/lib/compose.sh"
source "${SCRIPT_DIR}/lib/assertions.sh"
source "${SCRIPT_DIR}/lib/workload.sh"

mode="${1:-replay}"
case "$mode" in replay|concurrent-book) ;; *) die 'Invalid test mode';; esac
harness_pid=''
finish() {
    local rc=$?
    trap - EXIT
    set +e
    if (( STACK_OWNED == 1 )); then
        "${COMPOSE[@]}" stop -t "$SHUTDOWN_TIMEOUT" maxwell planck >/dev/null 2>&1
    fi
    if [[ -n "$harness_pid" ]]; then
        kill "$harness_pid" 2>/dev/null || true
        wait "$harness_pid" 2>/dev/null || true
    fi
    (exit "$rc")
    cleanup
}
wait_marker() {
    local marker="$1" deadline=$((SECONDS + STARTUP_TIMEOUT))
    while [[ ! -f "$ARTIFACT_DIR/$marker" ]]; do
        kill -0 "$harness_pid" 2>/dev/null || die 'Harness failed; inspect harness.log'
        (( SECONDS < deadline )) || die "Timed out waiting for $marker"
        sleep 0.1
    done
}
init_test "tcp-recovery-stack"
require_command python3
ferrumdesk_bin="${FARADAY_PLANCK_LIVE_BIN:-}"
snapshot_rows=5
snapshot_orders=100009
snapshot_events=10
if [[ -n "$ferrumdesk_bin" ]]; then
    [[ "$mode" == replay ]] || die 'Ferrumdesk mode requires the replay test'
    [[ -f "$ferrumdesk_bin" && -x "$ferrumdesk_bin" ]] ||
        die 'FARADAY_PLANCK_LIVE_BIN must name the packaged executable'
    ferrumdesk_bin="$(realpath -- "$ferrumdesk_bin")"
    snapshot_rows=1
    snapshot_orders=100002
    snapshot_events=2
fi
final_orders=$((snapshot_orders + 1))
final_rows=$((snapshot_rows + 1))
case "${FARADAY_REPLAY_FILL:-0}" in
    0) ;;
    1)
        [[ -n "$ferrumdesk_bin" && "$mode" == replay ]] ||
            die 'Fill mode requires the Ferrumdesk binary and replay mode'
        final_rows="$snapshot_rows"
        ;;
    *) die 'FARADAY_REPLAY_FILL must be 0 or 1' ;;
esac

[[ "$mode" == replay &&
   -n "$ferrumdesk_bin" &&
   "${FARADAY_REPLAY_FILL:-0}" == 1 ]] ||
    die 'Requires Ferrumdesk gated replay mode'
assert_equal 'Single shard' 1 "$(compose_env PLANCK_SHARDS 1)"
assert_at_least 'Instruments' 2 "$MARKET_SYMBOLS"
assert_equal 'Band low' 0 "$MARKET_BAND_LOW"
assert_at_least 'Band ticks' 20006 "$MARKET_BAND_TICKS"
assert_equal 'Stream' 0 "$(compose_env MAXWELL_STREAM_ID 0)"
COMPOSE=(docker compose -f compose.yaml -f compose.recovery.yaml)
"${COMPOSE[@]}" config --format json >"$ARTIFACT_DIR/base.json"
python3 - "$ARTIFACT_DIR" <<'PY'
import ipaddress, json, pathlib, sys
p = pathlib.Path(sys.argv[1]); base = json.loads((p/'base.json').read_text())
services = base['services']; network = base['networks']['trading']['ipam']['config'][0]
gateway = network.get('gateway') or str(next(ipaddress.ip_network(network['subnet']).hosts()))
planck = list(services['planck']['command']); maxwell = list(services['maxwell']['command'])
def get(cmd, flag): return cmd[cmd.index(flag)+1]
def put(cmd, flag, value): cmd[cmd.index(flag)+1] = value
feed = get(planck, '--feed'); recovery = get(maxwell, '--tcp-recovery')
# Dedicated test-only listeners on the Docker bridge gateway.
put(planck, '--feed', gateway+':39100'); put(maxwell, '--tcp-recovery', gateway+':39102')
for name, cmd in [('planck',planck),('maxwell',maxwell)]:
    cmd.extend(['--book-export', f'/var/lib/{name}/book.csv'])
(p/'override.json').write_text(json.dumps({'services':{'planck':{'command':planck},'maxwell':{'command':maxwell}}}))
(p/'proxy.json').write_text(json.dumps(dict(gateway=gateway, feed=feed, recovery=recovery, order_port=int(get(planck,'--listen').rsplit(':',1)[1]))))
PY
COMPOSE+=(-f "$ARTIFACT_DIR/override.json")
"${COMPOSE[@]}" config --quiet
"${COMPOSE[@]}" config >"$ARTIFACT_DIR/compose.resolved.yaml"
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
claim_stack
start_planck
historical_client_id=1000
if [[ -n "$ferrumdesk_bin" ]]; then
    historical_client_id=1999
fi
run_loadgen historical 100000 0 1 32 "$historical_client_id"
# No history-capacity restriction: this workload intentionally exceeds it.
previous='' stable=0 deadline=$((SECONDS + CONVERGENCE_TIMEOUT))
while (( SECONDS < deadline )); do
    ensure_running planck
    collect_service_log planck "$PLANCK_LOG"
    historical="$(planck_feed_stat messages)"
    if [[ "$historical" =~ ^[1-9][0-9]*$ && "$(planck_engine_stat accepted)" == 100000 && "$(planck_engine_stat resting)" == 0 && "$(planck_gateway_stat sessions)" == 0 && "$(planck_stat recovery messages)" == "$historical" ]]; then
        if [[ "$historical" == "$previous" ]]; then stable=$((stable+1)); else stable=1; fi
        previous="$historical"
        if (( stable >= 3 )); then break; fi
    else stable=0; previous=''; fi
    sleep 1
done
assert_at_least 'Historical stability' 3 "$stable"
assert_at_least 'Large gap' 100001 "$historical"
assert_at_least 'Beyond UDP history' "$((HISTORY_CAPACITY+1))" "$historical"
python3 -u - "$ARTIFACT_DIR" "$mode" "$SCRIPT_DIR" "$ferrumdesk_bin" "$snapshot_rows" >"$ARTIFACT_DIR/harness.log" 2>&1 <<'PY' &
import csv, importlib.util, json, pathlib, socket, struct, subprocess, sys, threading, time, traceback, os
p=pathlib.Path(sys.argv[1]); mode=sys.argv[2]
ferrumdesk_bin = sys.argv[4]
snapshot_rows = int(sys.argv[5])
ferrumdesk = None
fill_during_replay = os.environ.get('FARADAY_REPLAY_FILL') == '1'
fill_gate = p / 'ferrumdesk-fill.go'
spec=importlib.util.spec_from_file_location('book_workload', pathlib.Path(sys.argv[3])/'book-workload.py')
b=importlib.util.module_from_spec(spec); spec.loader.exec_module(b)
cfg=json.loads((p/'proxy.json').read_text())
def endpoint(s):
    host,port=s.rsplit(':',1); return host,int(port)
feed=endpoint(cfg['feed']); recovery=endpoint(cfg['recovery']); gateway=cfg['gateway']
gate_dir = p / 'gate'
controller_dir = p / 'controller'

import contextlib


@contextlib.contextmanager
def managed_process(command, log_path, env=None):
    with log_path.open('x') as log:
        process = subprocess.Popen(
            command,
            env=env,
            stdout=log,
            stderr=subprocess.STDOUT,
        )

        try:
            yield process

        finally:
            if process.poll() is None:
                process.terminate()

                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)


def wait_path(path, process, timeout):
    deadline = time.monotonic() + timeout

    while not path.exists():
        if process.poll() is not None:
            raise RuntimeError(
                f'Process exited before {path.name}'
            )

        if time.monotonic() >= deadline:
            raise TimeoutError(
                f'Deadline expired: {path.name}'
            )

        time.sleep(0.02)


def read_book(path):
    with path.open(newline='') as stream:
        return [
            (
                int(row['instrument_id']),
                int(row['order_id']),
                row['side'],
                int(row['price_ticks']),
                int(row['remaining_quantity']),
            )
            for row in csv.DictReader(stream)
        ]


scripts = pathlib.Path(sys.argv[3])

gate_command = [
    sys.executable,
    str(scripts / 'recovery-gate.py'),
    '--udp-listen', gateway + ':39100',
    '--udp-target', cfg['feed'],
    '--tcp-listen', gateway + ':39102',
    '--tcp-target', cfg['recovery'],
    '--artifacts', str(gate_dir),
    '--mode', 'replay',
    '--snapshot-rows', '1',
    '--strict-wire',
]

with managed_process(
    gate_command,
    p / 'standalone-gate.log',
) as gate:

    wait_path(gate_dir / 'ready', gate, 10)

    with socket.create_connection(
        (recovery[0], cfg['order_port']),
        timeout=5,
    ) as sock:

        sock.settimeout(0.05)

        sock.setsockopt(
            socket.IPPROTO_TCP,
            socket.TCP_NODELAY,
            1,
        )

        client = b.Client(sock)
        client.login(2000)

        ready_path = p / 'ferrumdesk-expected.csv'

        env = dict(
            os.environ,
            PLANCK_TEST_ADDR=(
                f"{recovery[0]}:{cfg['order_port']}"
            ),
            PLANCK_TEST_READY_FILE=str(ready_path),
            PLANCK_TEST_FILL_GATE=str(fill_gate),
        )

        ferrumdesk_command = [
            ferrumdesk_bin,
            '--ignored',
            '--exact',
            'live_two_client_partial_fill',
            '--nocapture',
        ]

        with managed_process(
            ferrumdesk_command,
            p / 'ferrumdesk.log',
            env=env,
        ) as ferrumdesk:

            deadline = time.monotonic() + 15

            while not ready_path.exists():
                if ferrumdesk.poll() is not None:
                    raise RuntimeError(
                        'Ferrumdesk exited before readiness'
                    )

                if gate.poll() is not None:
                    raise RuntimeError(
                        'Recovery gate exited prematurely'
                    )

                if time.monotonic() >= deadline:
                    raise TimeoutError(
                        'Ferrumdesk readiness deadline expired'
                    )

                client.send(4)
                time.sleep(0.2)

            rows = read_book(ready_path)

            if (
                len(rows) != 1
                or rows[0][0] != 1
                or rows[0][2:] != ('SELL', 10004, 6)
            ):
                raise RuntimeError(
                    f'Unexpected initial book: {rows!r}'
                )

            def tick():
                try:
                    kind, _ = client.receive(
                        time.monotonic() + 0.08
                    )

                    raise RuntimeError(
                        f'Unexpected order report {kind}'
                    )

                except TimeoutError:
                    pass

            controller_command = [
                sys.executable,
                str(scripts / 'recovery-controller.py'),
                '--gate-dir', str(gate_dir),
                '--fill-gate', str(fill_gate),
                '--artifacts', str(controller_dir),
                '--mode', 'replay',
            ]

            with managed_process(
                controller_command,
                p / 'controller.log',
            ) as controller:

                (p / 'ready').touch()

                while controller.poll() is None:
                    if gate.poll() is not None:
                        raise RuntimeError(
                            'Recovery gate exited prematurely'
                        )

                    if ferrumdesk.poll() is not None:
                        raise RuntimeError(
                            'Ferrumdesk exited prematurely'
                        )

                    tick()

                if controller.returncode != 0:
                    raise RuntimeError(
                        'Controller failed; see controller.log'
                    )

            expected_path = (
                controller_dir / 'expected.csv'
            )

            final = read_book(expected_path)

            if final != [(*rows[0][:4], 4)]:
                raise RuntimeError(
                    f'Final order identity mismatch: {final!r}'
                )

            (p / 'expected.csv').write_bytes(
                expected_path.read_bytes()
            )

            (p / 'gate.json').write_bytes(
                (gate_dir / 'gate.json').read_bytes()
            )

            (p / 'released').touch()

            print(
                'STANDALONE_RECOVERY_COMPLETE',
                flush=True,
            )

            try:
                while True:
                    if gate.poll() is not None:
                        raise RuntimeError(
                            'Recovery gate exited prematurely'
                        )

                    tick()

            except (
                EOFError,
                ConnectionResetError,
                BrokenPipeError,
            ):
                if ferrumdesk.wait(timeout=10) != 0:
                    raise RuntimeError(
                        'Ferrumdesk did not exit cleanly'
                    )

                print('VENUE_CLOSED', flush=True)

    gate.terminate()

    if gate.wait(timeout=15) != 0:
        raise RuntimeError(
            'Recovery gate did not exit cleanly'
        )
PY
harness_pid=$!
wait_marker ready
# Let the initial resting orders reach the recovery mirror before startup.
sleep 2
collect_service_log planck "$PLANCK_LOG"
assert_equal 'Initial resting orders' "$snapshot_rows" "$(planck_engine_stat resting)"
assert_equal 'Initial accepted orders' "$snapshot_orders" "$(planck_engine_stat accepted)"
start_maxwell
wait_marker released
checkpoint="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["checkpoint"])' "$ARTIFACT_DIR/gate.json")"
assert_equal 'Snapshot checkpoint' "$((historical+snapshot_events))" "$checkpoint"
final=$((checkpoint+1))
stable=0 deadline=$((SECONDS+RECOVERY_TIMEOUT))
while (( SECONDS < deadline )); do
    ensure_running planck; ensure_running maxwell
    kill -0 "$harness_pid" || die 'Harness exited prematurely'
    collect_logs
    if [[ "$(planck_feed_stat messages)" == "$final" && "$(planck_engine_stat accepted)" == "$final_orders" && "$(planck_engine_stat resting)" == "$final_rows" && "$(maxwell_status_stat next_expected)" == "$((final+1))" && "$(maxwell_status_stat synchronized)" == true ]]; then
        stable=$((stable+1)); if (( stable>=3 )); then break; fi
    else stable=0; fi
    sleep 1
done
assert_at_least 'Stable convergence' 3 "$stable"
stop_trading_services
wait "$harness_pid"; harness_pid=''
assert_clean_shutdown

python3 "$SCRIPT_DIR/verify-recovery-gate.py" \
    "$ARTIFACT_DIR/gate/gate-final.json" \
    --mode replay \
    --expected-checkpoint "$checkpoint" \
    --output "$ARTIFACT_DIR/gate-verified.json"

assert_equal 'Accepted orders' "$final_orders" "$(planck_engine_stat accepted)"
assert_equal 'Final published events' "$final" "$(planck_feed_stat messages)"
assert_equal 'Recovery mirror' "$final" "$(planck_stat recovery messages)"
assert_equal 'Snapshots made' 1 "$(planck_stat recovery made)"
assert_equal 'Resting orders' "$final_rows" "$(planck_engine_stat resting)"
assert_equal 'Disconnect cancels' 0 "$(planck_engine_stat disconnect_cancels)"
assert_equal 'Engine stalls' 0 "$(planck_engine_stat stalls)"
assert_equal 'Gateway protocol errors' 0 "$(planck_gateway_stat protocol_errors)"
assert_equal 'Gateway unsent' 0 "$(planck_gateway_stat unsent)"
for key in refused rejected protocol_errors timeouts overruns streams_lost tee_dropped; do
    assert_equal "TCP $key" 0 "$(planck_stat recovery "$key")"
done
for key in retransmit_requests retransmitted refused; do
    assert_equal "UDP $key" 0 "$(planck_feed_stat "$key")"
done
if [[ "$mode" == replay ]]; then
    assert_positive 'TCP replay requests' "$(planck_stat recovery replays)"
    assert_equal 'TCP replayed events' 1 "$(planck_stat recovery replayed)"
else
    assert_equal 'TCP replay requests' 0 "$(planck_stat recovery replays)"
    assert_equal 'TCP replayed events' 0 "$(planck_stat recovery replayed)"
fi
assert_equal 'Maxwell cursor' "$((final+1))" "$(summary_value 'Next upstream sequence')"
assert_equal 'Maxwell synchronized' true "$(summary_value 'Synchronized')"
assert_equal 'Maxwell books consistent' true "$(summary_value 'Books consistent')"
assert_equal 'Maxwell resting orders' "$final_rows" "$(summary_value 'Resting orders')"
assert_equal 'Resynchronizations' 1 "$(summary_value 'Resynchronizations')"
assert_equal 'Publication watermark' 0 "$(summary_value 'Publication watermark')"
for key in 'Blocked events' 'Rejected datagrams' 'Foreign datagrams' 'Retransmission requests'; do
    assert_equal "Maxwell $key" 0 "$(summary_value "$key")"
done
for service in planck maxwell; do
    docker cp "$(container_id "$service"):/var/lib/$service/book.csv" "$ARTIFACT_DIR/$service.csv"
    python3 "$SCRIPT_DIR/book-verify.py" "$ARTIFACT_DIR/expected.csv" "$ARTIFACT_DIR/$service.csv" | tee "$ARTIFACT_DIR/verify-$service.log"
done
python3 "$SCRIPT_DIR/book-verify.py" "$ARTIFACT_DIR/planck.csv" "$ARTIFACT_DIR/maxwell.csv" | tee "$ARTIFACT_DIR/verify-pair.log"
printf 'mode=%s\ncheckpoint=%s\nfinal_events=%s\ntcp_replays=%s\ntcp_replayed_events=%s\nresting_orders=%s\nresult=passed\n' "$mode" "$checkpoint" "$final" "$(planck_stat recovery replays)" "$(planck_stat recovery replayed)" "$final_rows" >"$ARTIFACT_DIR/results.env"

