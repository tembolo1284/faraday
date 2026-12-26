"""Gate 4C.3. Exercise two leader losses during local paper publication."""
import json
import signal
import socket
import subprocess as sp
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gate4c as g

tmp, out = map(Path, sys.argv[1:])
fl = tmp / "target/debug"
nodes = (1, 2, 3)
addr, live, stages = {}, {}, []


def start(n, tag):
    peers = ",".join(f"{i}={addr[i]}" for i in nodes)
    with (out/f"node-{n}-{tag}.log").open("xb") as log:
        live[n] = sp.Popen([
            fl/"fl-server", "--node-id", str(n), "--listen", addr[n],
            "--peers", peers, "--data-dir", out/f"data-{n}", "--no-metrics"
        ], stdin=sp.DEVNULL, stdout=log, stderr=sp.STDOUT, env=g.ENV)


def agreement(text):
    if "unreachable:" in text:
        return
    rows = [line.split() for line in text.splitlines()[1:]]
    if len(rows) != len(live) or any(len(r) < 8 for r in rows):
        return
    states = {int(r[1]): r for r in rows}
    g.check(states.keys() == live.keys(), "wrong node IDs")
    leaders = [n for n, r in states.items() if r[2] == "leader"]
    if len(leaders) != 1:
        return
    leader, = leaders
    term, index = states[leader][3], states[leader][6]
    for n, r in states.items():
        g.check(r[0] == "http://" + addr[n], "endpoint mismatch")
        role = "leader" if n == leader else "follower"
        if r[2:8] != [role, term, str(leader), index, index, index]:
            return
    if int(term) > 0 and int(index) > 0:
        return leader, int(term), int(index)


def snapshot(tag, rows=None):
    g.check(len(live) >= 2, "no majority")
    endpoints = ",".join(addr[n] for n in sorted(live))
    deadline = time.monotonic() + 40
    while time.monotonic() < deadline:
        g.check(all(p.poll() is None for p in live.values()), "node exited at " + tag)
        proc = sp.run([fl/"fl", "--endpoints", endpoints, "--timeout", "1", "status"],
                      env=g.ENV, stdin=sp.DEVNULL, stdout=sp.PIPE, stderr=sp.STDOUT,
                      timeout=6, text=True)
        (out/f"{tag}.status").write_text(proc.stdout)
        state = agreement(proc.stdout) if proc.returncode == 0 else None
        if state:
            break
        time.sleep(.1)
    else:
        raise RuntimeError("no convergence at " + tag)
    leader, term, index = state
    if rows is not None:
        for n in sorted(live):
            data = g.cli(fl, addr[n], "consume", g.TOPIC)
            (out/f"{tag}-{n}.tsv").write_bytes(data)
            g.check(data == g.stream(rows), f"{tag} node {n} stream mismatch")
    count = len(rows) if rows is not None else 0
    stages.append(dict(stage=tag, nodes=sorted(live), leader=leader, term=term,
                       applied=index, reports=count))
    print(tag, "leader", leader, "term", term, "applied", index, "reports", count, flush=True)
    return state


def run():
    single = out/"single"
    baseline = json.loads((single/"report.json").read_bytes())
    rev = (out/"source.txt").read_text().splitlines()[0]
    prev = (single/"source.txt").read_text().splitlines()[0]
    g.check(baseline["faraday"] == prev and baseline["ferrumlog"] == g.PIN
            and baseline["source_sha256"] == g.sha(single/"source.txt")
            and baseline["live_trading"] is False and baseline["aws_verified"] is False
            and baseline["reports"] == 10 and baseline["replay_appends"] == 0
            and baseline["committed_sha256"] == g.sha(single/"committed.tsv"), "4C.2 report")
    data = (single/"committed.tsv").read_bytes()
    rows = [line.split("\t", 2)[1:] for line in data.decode().splitlines()]
    g.check(len(rows) == len({k for k, _ in rows}) == 10, "report identities")
    g.check(data == g.stream(rows) == (single/"expected.tsv").read_bytes(), "4C.2 stream")
    events = [json.loads(v) for _, v in rows]
    g.check(events[0]["history"] != events[5]["history"], "shared venue history")
    for i in (0, 5):
        group = events[i:i+5]
        g.check(len({r["history"] for r in group}) == 1 and
                [(r["client"], r["kind"]) for r in group] == [
                    (7, "accepted"), (8, "accepted"), (7, "executed"),
                    (8, "executed"), (7, "canceled")], "report order")
        g.check(all((r["match"], r["lots"], r["ticks"]) == (1, 4000, 9000000)
                    for r in group[2:4]), "unpaired executions")
    (out/"expected.tsv").write_bytes(data)

    ports = {n: socket.socket() for n in nodes}
    try:
        for n, sock in ports.items():
            sock.bind(("127.0.0.1", 0))
            addr[n] = f"127.0.0.1:{sock.getsockname()[1]}"
        for n in nodes:
            ports[n].close()
            start(n, "initial")
    finally:
        for sock in ports.values():
            sock.close()

    leader, _, _ = snapshot("ready")
    reply = g.cli(fl, addr[leader], "create-topic", g.TOPIC)
    g.check(reply.startswith(b"created topic "), "topic creation")
    g.reconcile(fl, addr[leader], rows[:3], 0)
    leader, term, index = snapshot("prefix", rows[:3])
    kills = []
    for a, b in ((3, 8), (8, 10)):
        old = leader
        p = live[old]
        g.check(p.poll() is None, "leader exited early")
        p.kill()
        g.check(p.wait(10) == -signal.SIGKILL, "leader kill failed")
        del live[old]
        kills.append(dict(node=old, term=term, reports=a))
        new = snapshot(f"elected-{a}", rows[:a])
        g.check(new[0] != old and new[1] > term and new[2] > index, "election")
        leader, term, _ = new
        g.reconcile(fl, addr[leader], rows[:b], a)
        majority = snapshot(f"majority-{b}", rows[:b])
        g.check(majority[:2] == new[:2] and majority[2] > new[2], "quorum write")
        start(old, f"return-{b}")
        g.check(snapshot(f"rejoined-{b}", rows[:b]) == majority, "rejoin drift")
        index = majority[2]

    g.reconcile(fl, addr[leader], rows, len(rows))
    g.check(snapshot("replay", rows) == majority, "replay changed Raft state")
    final = (out/f"replay-{leader}.tsv").read_bytes()
    g.check(final == data, "single-node and cluster streams differ")
    (out/"committed.tsv").write_bytes(final)
    for p in live.values():
        g.check(p.poll() is None, "unexpected exit")
        p.terminate()
    for p in live.values():
        g.check(p.wait(15) == 0, "shutdown failure")

    report = dict(schema="faraday-paper-raft-v1", ferrumlog=g.PIN,
                  faraday=rev, baseline_faraday=prev,
                  source_sha256=g.sha(out/"source.txt"), cluster_sha256=g.sha(out/"cluster.txt"),
                  single_sha256=g.sha(out/"single/report.json"),
                  endpoints=addr, stages=stages, leader_kills=kills, reports=len(rows),
                  committed_sha256=g.sha(out/"committed.tsv"),
                  replay_appends=len(final.splitlines()) - len(rows),
                  gate4_closed=False, aws_verified=False, live_trading=False)
    (out/"report.json").write_text(json.dumps(report, indent=2, sort_keys=True)+"\n")


if __name__ == "__main__":
    try:
        run()
    finally:
        for p in live.values():
            if p.poll() is None:
                p.kill()
            p.wait(10)
