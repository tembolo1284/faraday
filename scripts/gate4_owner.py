"""Local Planck single-writer handoff. Only disposable loopback venues."""
import json, os, re, secrets, signal, socket, struct, subprocess as sp
import tarfile, tempfile, time
from pathlib import Path

from gate4c import check, sha

ENV = {"PATH": "/usr/bin:/bin", "LC_ALL": "C"}
CAT = Path("fixtures/gate2-btc-usd.txt").resolve()
ARGS = ["--journal", "venue", "--shards", "1", "--symbols", "1",
        "--orders", "1024", "--instruments", CAT]


def wait(proc, condition):
    end = time.monotonic() + 12
    while proc.poll() is None and time.monotonic() < end:
        if condition():
            return
        time.sleep(.02)
    raise ValueError("Planck did not reach the expected state")


def receive(sock, size):
    data = b""
    while len(data) < size:
        chunk = sock.recv(size-len(data))
        check(chunk, "short v4 message")
        data += chunk
    return data


def login(sock, token, epoch):
    sock.sendall(struct.pack("<HHHHIIQQQ", 40, 1, 4, 0, 7, 0, token, epoch, 1))


def refused(addr, token, epoch, reason):
    with socket.create_connection(addr, 5) as sock:
        login(sock, token, epoch)
        raw = receive(sock, 8)
        check(raw == struct.pack("<HHI", 8, 3, reason), "wrong login rejection")
        return raw.hex()


def paused(p):
    pid, status = os.waitpid(p.pid, os.WNOHANG | os.WUNTRACED)
    return pid == p.pid and os.WIFSTOPPED(status) and os.WSTOPSIG(status) == signal.SIGSTOP


def trial(root, tools, death):
    (root/"venue").mkdir(parents=True)
    keys = [1 + secrets.randbits(62) for _ in range(2)]
    check(keys[0] != keys[1], "token collision")
    epochs, records = [], []
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sink:
        sink.bind(("127.0.0.1", 0))
        cmd = [tools/"planckd", *ARGS, "--durable", "--listen", "127.0.0.1:0",
               "--retransmit", "127.0.0.1:0", "--feed", f"127.0.0.1:{sink.getsockname()[1]}",
               "--huge", "off", "--idle", "sleep", "--heartbeat", "0", "--idle-timeout", "0",
               "--clients", tools/"clients", "--identity"]
        for i, mode in enumerate(("create", "resume")):
            (tools/"clients").write_text(f"7 {keys[i]}\n")
            log = root/mode
            with log.open("xb") as f:
                p = sp.Popen(cmd+[mode], cwd=root, env=ENV, stdin=sp.DEVNULL,
                             stdout=f, stderr=sp.STDOUT)
            try:
                wait(p, lambda: "\nready\n" in log.read_text())
                body = log.read_text()
                (h, gen, num), = re.findall(r"^identity history=([0-9a-f]{32}) generation=(\d+) epoch=(\d+)$", body, re.M)
                port, = re.findall(r"^order entry on 127\.0\.0\.1:(\d+)$", body, re.M)
                addr, epoch = ("127.0.0.1", int(port)), int(num)
                if not i:
                    history = h
                check(int(h, 16) and h == history and int(gen) == i+1 and
                      0 < epoch < 2**64 and epoch not in epochs, "venue identity")
                # Test the inactive token before anyone owns the session.
                bad = refused(addr, keys[1-i], epoch, 0)
                with socket.create_connection(addr, 5) as s:
                    login(s, keys[i], epochs[0] if i else 0)
                    ack = receive(s, 40)
                    check(struct.unpack("<HHHHQQQQ", ack) == (40,2,7,0,epoch,1,1+2*i,i), "login")
                    duplicate = refused(addr, keys[i], epoch, 1)
                    if not i:
                        # One noncrossing IOC on an empty synthetic BTC book.
                        s.sendall(struct.pack("<HHHBBQiIB7x", 32,16,1,0,0,1,9000000,1,1))
                    pair = receive(s, 64)
                    a, b = struct.iter_unpack("<HHIQQQ", pair)
                    check(a[:4] == (32,32,0,1) and a[4] > 0 and
                          b[:5] == (32,35,1,a[4],1), "IOC reports")
                    if not i:
                        original = pair
                        p.send_signal(signal.SIGSTOP)
                        wait(p, lambda: paused(p))
                        protected = [root/"venue"/n for n in ("venue.identity", "shard-00.journal")]
                        before = list(map(sha, protected))
                        other = sp.run(cmd+["resume"], cwd=root, env=ENV, stdin=sp.DEVNULL,
                                       stdout=sp.PIPE, stderr=sp.STDOUT, timeout=10)
                        (root/"contender").write_bytes(other.stdout)
                        check(other.returncode == 1 and b"journal ownership or identity refused: WouldBlock" in other.stdout
                              and before == list(map(sha, protected)) and p.poll() is None, "contender")
                        if death == signal.SIGTERM:
                            p.send_signal(signal.SIGCONT)
                    check(pair == original, "changed replay")
                    sig = signal.SIGTERM if i else death
                    p.send_signal(sig)
                    check(p.wait(10) == (-9 if sig == signal.SIGKILL else 0), "shutdown")
                epochs.append(epoch)
                records.append(dict(epoch=epoch, generation=i+1, inactive=bad,
                                    duplicate=duplicate, login=ack.hex(), reports=pair.hex()))
            finally:
                if p.poll() is None:
                    p.kill()
                p.wait()
            audit = sp.check_output([tools/"planck-state-audit", *ARGS], cwd=root,
                                    env=ENV, text=True, timeout=15)
            (root/(mode+".audit")).write_text(audit)
            check(audit.startswith(f"audit_version=1 history={history} generation={i+1}\n")
                  and f"commands={i+2} reports=2 events=0 trades=0 resting=0\n" in audit
                  and audit.endswith("state audit verified\n"), "audit")
            fields = audit.splitlines()[2].split()[2:]
            if not i:
                fingerprints = fields
            check(len(fields) == 4 and fields == fingerprints, "state divergence")
    dump = sp.check_output([tools/"planck-replay", "--file", "venue/shard-00.journal",
                            "--dump"], cwd=root, env=ENV, text=True, timeout=15)
    (root/"journal.txt").write_text(dump)
    check([x.split(" ", 2)[2] for x in dump.splitlines()[1:4]] ==
          ["all sessions closed", "session=7 buy symbol=1 qty=1 price=9000000 ioc client_order_id=1",
           "all sessions closed"] and "commands=3 new_orders=1 " in dump and
          dump.endswith("intact\n"), "unexpected command")
    print(death.name, history, "blocked contender, rejected stale token, replayed 2 reports")
    return dict(history=history, transition=death.name, sessions=records, protected=before)


def exercise(run, digest, tree, *, fork=False, guard=False, handoff=False):
    native = run/"native"
    manifest = json.loads((native/"run/gate3/manifest.json").read_bytes())
    hashes = manifest["hashes"]
    pins = dict(x.split() for x in (native/"pins").read_text().splitlines())
    pin = dict(x.split() for x in Path("fixtures/gate4d.pins").read_text().splitlines())
    check(pins == manifest["commits"] and pins["planck"] == pin["planck"] and
          hashes[CAT.name] == sha(CAT), "wrong package or catalog")
    if fork or guard or handoff:
        check(pins == dict(pin, faraday=pins.get("faraday")), "unexpected sibling pins")
    kind = "guard." if guard else "fork." if fork else "fence."
    kind = "handoff." if handoff else kind
    out = Path(tempfile.mkdtemp(prefix=kind, dir=run.parent))
    print("Local ownership evidence", out, flush=True)
    with tempfile.TemporaryDirectory() as tmp:
        tools = Path(tmp)
        with tarfile.open(native/"paper.tar.gz") as package:
            for name in ("planckd", "planck-state-audit", "planck-replay"):
                member = package.getmember("./build/apps/"+name)
                check(member.isfile(), "expected regular file")
                exe = tools/name
                exe.write_bytes(package.extractfile(member).read())
                check(sha(exe) == hashes[name], "binary mismatch")
                exe.chmod(0o700)
        if handoff:
            from gate4_handoff import demonstrate
            schema = "faraday-v4-handoff-v1"
            trials = [demonstrate(out/name, tools, name)
                      for name in ("commit_first", "transfer_first")]
        elif guard:
            from gate4_guard import demonstrate
            schema = "faraday-v4-guard-v1"
            trials = [demonstrate(out/name, tools, name)
                      for name in ("replacement", "original")]
        elif fork:
            from gate4_fork import demonstrate
            schema = "faraday-v4-fork-v1"
            trials = [demonstrate(out, tools)]
        else:
            schema = "faraday-owner-v1"
            trials = [trial(out/s.name, tools, s) for s in (signal.SIGTERM, signal.SIGKILL)]
            check(len({t["history"] for t in trials}) == 2, "reused history")
    report = dict(schema=schema, scope="loopback", live_trading=False,
                  source=run.name, digest=digest, pins=pins, trials=trials)
    (out/"report.json").write_text(json.dumps(report, sort_keys=True, indent=2)+"\n")
    (out/"faraday.tree").write_text(tree+"\n")
    files = sorted(p for p in out.rglob("*") if p.is_file())
    sums = out/"evidence.sha256"
    sums.write_text("".join(f"{sha(p)}  {p.relative_to(out)}\n" for p in files))
    return out, sha(sums)
