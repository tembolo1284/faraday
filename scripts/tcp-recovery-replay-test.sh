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
init_test "tcp-recovery-$mode"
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
held=threading.Event(); release=threading.Event(); watermark=threading.Event(); changed=threading.Event()
checkpoint=0; dropped=0; forwarded=0

def exact(s,n):
    out=bytearray()
    while len(out)<n:
        part=s.recv(n-len(out))
        if not part: raise EOFError('short recovery frame')
        out.extend(part)
    return bytes(out)
def frame(s):
    h=exact(s,4); size,kind,res=struct.unpack('<HBB',h)
    if not 4<=size<=1400 or res: raise RuntimeError('invalid recovery frame')
    return kind,h+exact(s,size-4)
def guarded(fn):
    try: fn()
    except BaseException:
        traceback.print_exc(); os._exit(1)

udp=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); udp.bind((gateway,39100))
listener = socket.socket()
listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
listener.bind((gateway, 39102))
listener.listen(8)
def relay():
    global dropped,forwarded
    while True:
        data,_=udp.recvfrom(65535)
        seq,count,stream,res=struct.unpack_from('<QHHI',data)
        if stream or res: raise RuntimeError('unexpected UDP header')
        if count and mode=='replay':
            if held.is_set(): dropped+=count
            continue
        udp.sendto(data,feed)
        if count and held.is_set(): forwarded+=count
        if not count and changed.is_set() and seq>checkpoint+1: watermark.set()

def proxy():
    global checkpoint
    while True:
        downstream,_=listener.accept()
        with downstream, socket.create_connection(recovery,timeout=3) as upstream:
            downstream.settimeout(5); upstream.settimeout(3)
            kind,request=frame(downstream); upstream.sendall(request)
            kind2,first=frame(upstream)
            if kind==0x50 and kind2==0x52:
                if held.is_set(): raise RuntimeError('unexpected second snapshot')
                checkpoint=struct.unpack_from('<Q',first,8)[0]
                count=struct.unpack_from('<I',first,16)[0]
                if count != snapshot_rows:
                    raise RuntimeError(f'expected {snapshot_rows} snapshot rows, got {count}')
                payload=first+b''.join(frame(upstream)[1] for _ in range(count))
                end_kind,end=frame(upstream)
                if end_kind!=0x53: raise RuntimeError('missing snapshot end')
                payload+=end; held.set()
                print(f'SNAPSHOT_HELD checkpoint={checkpoint} rows={count}',flush=True)
                if not release.wait(4): raise TimeoutError('snapshot gate deadline')
                downstream.sendall(payload)
            elif kind==0x51 and kind2==0x54:
                count=struct.unpack_from('<I',first,16)[0]
                downstream.sendall(first+b''.join(frame(upstream)[1] for _ in range(count)))
                print(f'REPLAY_FORWARDED count={count}',flush=True)
            else: raise RuntimeError(f'unexpected recovery exchange {kind:#x}/{kind2:#x}')

for fn in (relay,proxy): threading.Thread(target=guarded,args=(fn,),daemon=True).start()
with socket.create_connection((recovery[0],cfg['order_port']),timeout=5) as sock:
    sock.settimeout(.05); sock.setsockopt(socket.IPPROTO_TCP,socket.TCP_NODELAY,1)
    client=b.Client(sock); client.login(2000)
    if ferrumdesk_bin:
        ready_path = p / 'ferrumdesk-expected.csv'
        env = dict(os.environ,
                   PLANCK_TEST_ADDR=f"{recovery[0]}:{cfg['order_port']}",
                   PLANCK_TEST_READY_FILE=str(ready_path))
        env.pop('PLANCK_TEST_FILL_GATE', None)
        if fill_during_replay:
            env['PLANCK_TEST_FILL_GATE'] = str(fill_gate)
        with (p / 'ferrumdesk.log').open('x') as log:
            ferrumdesk = subprocess.Popen(
                [ferrumdesk_bin, '--ignored', '--exact',
                 'live_two_client_partial_fill', '--nocapture'],
                env=env, stdout=log, stderr=subprocess.STDOUT,
            )
        deadline = time.monotonic() + 15
        while not ready_path.exists():
            if ferrumdesk.poll() is not None:
                raise RuntimeError('Ferrumdesk exited before readiness; see ferrumdesk.log')
            if time.monotonic() >= deadline:
                raise TimeoutError('Ferrumdesk readiness deadline expired')
            client.send(4)
            time.sleep(0.2)
        with ready_path.open(newline='') as expected:
            rows = [
                (int(row['instrument_id']), int(row['order_id']), row['side'],
                 int(row['price_ticks']), int(row['remaining_quantity']))
                for row in csv.DictReader(expected)
            ]
        if len(rows) != 1 or rows[0][0] != 1 or rows[0][2:] != ('SELL', 10004, 6):
            raise RuntimeError(f'unexpected Ferrumdesk book: {rows!r}')
    else:
        rows=b.workload(client)
    (p/'ready').touch()
    def tick():
        try:
            kind,_=client.receive(time.monotonic()+.08)
            raise RuntimeError(f'unexpected order report {kind}')
        except TimeoutError: pass
    while not held.is_set(): tick()
    # The actual venue snapshot is complete but Maxwell has not received it.
    # Add a new non-crossing order while recovery is outstanding.
    deadline = time.monotonic() + 2.8
    if fill_during_replay:
        changed.set()
        fill_gate.touch()
        final_book = fill_gate.with_suffix('.csv')
        fill_deadline = time.monotonic() + 2
        while not final_book.exists():
            if ferrumdesk.poll() is not None:
                raise RuntimeError('Ferrumdesk failed during the gated fill; see ferrumdesk.log')
            if time.monotonic() >= fill_deadline:
                raise TimeoutError('Ferrumdesk final book did not arrive before snapshot release')
            tick()
        with final_book.open(newline='') as expected:
            final = [
                (int(row['instrument_id']), int(row['order_id']), row['side'],
                 int(row['price_ticks']), int(row['remaining_quantity']))
                for row in csv.DictReader(expected)
            ]
        if final != [(*rows[0][:4], 4)]:
            raise RuntimeError(f'unexpected book after gated fill: {final!r}')
        rows = final
    else:
        oid=client.order(1,0,9997,35); rows.append((1,oid,'BUY',9997,35))
    changed.set()
    with (p/'expected.csv').open('x',newline='') as f:
        writer=csv.writer(f,lineterminator='\n'); writer.writerow(['instrument_id','order_id','side','price_ticks','remaining_quantity']); writer.writerows(sorted(rows))
    while not watermark.is_set():
        if time.monotonic()>deadline: raise TimeoutError('no post-snapshot heartbeat')
        tick()
    # Allow Maxwell to observe the forwarded heartbeat before snapshot delivery.
    until=time.monotonic()+.25
    while time.monotonic()<until: tick()
    if mode=='replay' and dropped<1: raise RuntimeError('no post-snapshot loss')
    if mode=='concurrent-book' and forwarded<1: raise RuntimeError('no post-snapshot live events')
    (p/'gate.json').write_text(json.dumps(dict(checkpoint=checkpoint,dropped=dropped,forwarded=forwarded)))
    release.set(); (p/'released').touch()
    print(f'SNAPSHOT_RELEASED dropped={dropped} forwarded={forwarded}',flush=True)
    try:
        while True: tick()
    except (EOFError,ConnectionResetError,BrokenPipeError):
        if ferrumdesk is not None and ferrumdesk.wait(timeout=10) != 0:
            raise RuntimeError('Ferrumdesk did not exit cleanly; see ferrumdesk.log')
        print('VENUE_CLOSED',flush=True)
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

