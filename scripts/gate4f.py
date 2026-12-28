"""Gate 4F. Publish sealed Docker paper reports to a fresh loopback cluster."""
import hashlib, json, os, signal, socket, struct, sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gate4_raft as q

g, out, fl = q.g, q.out, q.fl
check = g.check
src = Path(os.environ["GATE4E"])
root = src / "docker/run/gate3"


def sealed(path, digest):
    raw = path.read_bytes()
    check(hashlib.sha256(raw).hexdigest() == digest, f"changed {path}")
    return raw


def collect(item):
    s, d = item["settlement"], item["decision"]
    h, mode, cash = s["history"], item["mode"], item["cash"]
    run = root / item["run"]
    proof = json.loads(sealed(run/"continuation.json", item["proof"]))
    a, r = proof["after"], proof["resume"]
    check(h == a["history"] == r["history"] == r["resumed_history"]
          and a["generation"] == r["resumed_generation"] == 2
          and (a["reports"], a["trades"], a["resting"]) == (5, 1, 0)
          and r["epoch"] != r["resumed_epoch"] == d["review_epoch"], "continuity")
    check((s["filled"], s["canceled"], s["buyer_btc"], s["seller_btc"]) == (4000,6000,4000,0)
          and s["held"] == "0" and s["seller_cash"] == str(1360*10**16)
          and d["sent"] is False and d["free_final"] == s["cash"] == str((cash-360)*10**16)
          and d["decision"] == ("InsufficientUsd" if cash == 1000 else "NotSubmitted")
          and s["recovery_cancel"] == r["open"] == (mode != "closed"), "settlement")
    files = {k: sealed(run/k, v) for k, v in proof["files"].items()}
    rows, orders, times = [], [], []
    for role, cid in (("maker",7), ("taker",8)):
        raw = files[f"riskrt-state/{role}/resume.reports"]
        header, *reports = [json.loads(line.split(b" ",1)[1]) for line in raw.splitlines()]
        check(header["instance_id"] == "managed-v1-"+h and header["client_id"] == cid
              and header["environment"] == "paper" and header["version"] == 1
              and header["epoch"] == r["resumed_epoch"], "report identity")
        check([p["sequence"] for p in reports] == ([1,2,3] if cid == 7 else [1,2]), "sequence")
        wires = [bytes(p["wire_bytes"]) for p in reports]
        size, tag, pad, client_order, oid, accepted = struct.unpack("<HHIQQQ", wires[0])
        check((size,tag,pad,client_order) == (32,32,0,1) and oid > 0, "accept")
        orders.append(oid)
        leaves = 6000 if cid == 7 else 0
        *fill, ts = struct.unpack("<HHIQQiIIIQ", wires[1])
        check(fill == [48,34,cid-7,oid,s["match"],9000000,4000,leaves,0]
              and ts >= accepted, "fill")
        times.append(ts)
        prefix = f"planck:h{h}:{cid}:{oid}:"
        if cid == 7:
            *cancel, end = struct.unpack("<HHIQIIQ", wires[2])
            check(cancel == [32,35,2 if r["open"] else 0,oid,6000,0] and end >= ts
                  and oid == s["order"] and prefix+"cancelled" == s["buyer"], "cancel")
        else:
            check(prefix+"filled" == s["seller"], "seller terminal")
        for seq, wire in enumerate(wires, 1):
            event = dict(history=h, client=cid, order=oid, report=seq, instrument="BTC-USD",
                         kind=("accepted","executed","canceled")[seq-1], wire_hex=wire.hex(),
                         mode=mode, proof=item["proof"], opening_cents=cash)
            if seq == 2:
                event.update(match=s["match"], lots=4000, ticks=9000000, leaves=leaves, role=role)
            if seq == 3:
                event.update(lots=6000, recovery_cancel=r["open"])
            rows.append((prefix+str(seq), json.dumps(event, sort_keys=True, separators=(",",":"))))
    check(orders[0] != orders[1] and times[0] == times[1], "unpaired trade")
    return [rows[i] for i in (0,3,1,4,2)]


def load():
    parity = json.loads((src/"report.json").read_bytes())
    report = json.loads((root/"report.json").read_bytes())
    check(parity["schema"] == "faraday-4e-v1" and parity["histories"] == 30
          and parity["status"] == report["status"] == "passed"
          and report["live_trading"] is False and parity["live_trading"] is False
          and report["manifest"] == g.sha(root/"manifest.json"), "source")
    runs = report["runs"]
    check([(x["mode"],x["cash"]) for x in runs] ==
          [(m,c) for m in ("closed","term","kill") for c in (1000,10000)], "coverage")
    rows = [row for x in runs for row in collect(x)]
    check(len({x["settlement"]["history"] for x in runs}) == 6 and
          len(rows) == len({k for k,v in rows}) == 30, "reused identity")
    return rows


def publish(rows):
    ports = {n: socket.socket() for n in q.nodes}
    try:
        for n, sock in ports.items():
            sock.bind(("127.0.0.1",0))
            q.addr[n] = f"127.0.0.1:{sock.getsockname()[1]}"
        for n in q.nodes:
            ports[n].close()
            q.start(n,"initial")
    finally:
        for sock in ports.values():
            sock.close()
    leader, _, _ = q.snapshot("ready")
    check(g.cli(fl,q.addr[leader],"create-topic",g.TOPIC).startswith(b"created topic "), "topic")
    g.reconcile(fl,q.addr[leader],rows[:3],0)
    state = q.snapshot("first",rows[:3])
    for start, end in ((3,28),(28,30)):
        old, term, index = state
        p = q.live[old]
        check(p.poll() is None, "leader exited")
        p.kill()
        check(p.wait(10) == -signal.SIGKILL, "leader kill")
        del q.live[old]
        leader, new_term, applied = q.snapshot(f"elected-{start}",rows[:start])
        check(leader != old and new_term > term and applied > index, "election")
        g.reconcile(fl,q.addr[leader],rows[:end],start)
        state = q.snapshot(f"majority-{end}",rows[:end])
        check(state == (leader,new_term,applied+end-start), "unexpected Raft append count")
        q.start(old,f"return-{end}")
        check(q.snapshot(f"rejoined-{end}",rows[:end]) == state, "rejoin")
    addr = q.addr[state[0]]
    for bad in (rows[:-1], rows+[rows[0]], rows[::-1], rows[:3]+[rows[8]]+rows[4:]):
        try:
            g.reconcile(fl,addr,bad,len(bad))
        except ValueError as err:
            check(str(err) == "unexpected committed prefix", "wrong refusal")
        else:
            raise RuntimeError("unsafe replay accepted")
    check(load() == rows, "source changed")
    g.reconcile(fl,addr,rows,len(rows))
    check(q.snapshot("replay",rows) == state, "replay changed Raft state")
    for p in q.live.values():
        p.terminate()
    for p in q.live.values():
        check(p.wait(15) == 0, "shutdown")


if __name__ == "__main__":
    rows = load()
    if sys.argv[1] == "--verify":
        check(g.stream(rows) == (out/"expected.tsv").read_bytes(), "journal mismatch")
        sys.exit(0)
    (out/"expected.tsv").write_bytes(g.stream(rows))
    print("Verified 6 managed settlements and 30 sealed paper reports", flush=True)
    try:
        publish(rows)
    finally:
        for p in q.live.values():
            if p.poll() is None:
                p.kill()
            p.wait(10)
    result = dict(schema="faraday-managed-raft-v1", ferrumlog=g.PIN, stages=q.stages,
                  source_sha256=g.sha(src/"evidence.sha256"), reports=len(rows), trades=6,
                  stream_sha256=g.sha(out/"expected.tsv"), leader_kills=2, refusals=4,
                  replay_appends=0, live_trading=False, aws_verified=False, gate4_closed=False)
    (out/"report.json").write_text(json.dumps(result,indent=2,sort_keys=True)+"\n")
