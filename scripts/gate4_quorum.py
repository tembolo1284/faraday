"""Gate 4C.6. Two recoveries of a stranded single-writer paper append."""
import contextlib
import io
import json
import signal
import socket
import subprocess as sp
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gate4_raft as q

g, out, fl = q.g, q.out, q.fl
check = g.check


def kill(n):
    p = q.live[n]
    check(p.poll() is None, "early exit")
    p.kill()
    check(p.wait(10) == -signal.SIGKILL, "missing kill")
    del q.live[n]


def isolate(rows, i, state):
    old, term, index = state
    a, b = sorted(set(q.live) - {old})
    kill(a)
    kill(b)
    addr = q.addr[old]
    p = sp.run([fl/"fl", "--endpoints", addr, "--timeout", "5",
                "produce", g.TOPIC, "--key", *rows[i]],
               stdin=sp.DEVNULL, capture_output=True, timeout=15, env=g.ENV)
    error = out/f"client-{i}.txt"
    error.write_bytes(p.stderr)
    check(p.returncode == 1 and not p.stdout and
          b"after 1 try: leadership changed before the write was confirmed" in p.stderr,
          f"expected a stranded proposal, inspect {error}")
    raw = g.cli(fl, addr, "status")
    (out/f"minority-{i}.status").write_bytes(raw)
    _, line = raw.decode().splitlines()
    r = line.split()
    check(r[:2] == ["http://"+addr, str(old)] and
          r[2] in ("follower", "candidate") and int(r[3]) >= term and r[4] == "-" and
          list(map(int, r[5:8])) == [index+1, index, index], "unsafe minority state")
    visible = g.cli(fl, addr, "consume", g.TOPIC)
    (out/f"minority-{i}.tsv").write_bytes(visible)
    check(visible == g.stream(rows[:i]), "uncommitted record visible")
    print("Isolated", old, "last / commit / applied", *r[5:8], flush=True)
    if i == 3:
        q.start(a, "restore-3")
        return b
    kill(old)
    q.start(a, "restore-8")
    q.start(b, "restore-8")
    return old


def recover(rows, i, end, state):
    missing = isolate(rows, i, state)
    with contextlib.redirect_stdout(io.StringIO()):
        elected = q.snapshot(f"elected-{i}")
    q.stages[-1]["reports"] = None
    leader, term, index = elected
    check(len(q.live) == 2 and missing not in q.live, "wrong majority")
    check(term > state[1] and index > state[2], "no new committed term")
    copies = []
    for n in sorted(q.live):
        data = g.cli(fl, q.addr[n], "consume", g.TOPIC)
        (out/f"observed-{i}-{n}.tsv").write_bytes(data)
        copies.append(data)
    check(len(copies) == 2 and copies[0] == copies[1], "majority disagrees")
    count = len(copies[0].splitlines())
    check(count in (i, i+1) and copies[0] == g.stream(rows[:count]), "unsafe prefix")
    check(q.snapshot(f"confirmed-{i}", rows[:count]) == elected, "election drift")
    action = "skip" if count > i else "append_once"
    check((i, count) in ((3, 4), (8, 8)), "unexpected recovery path")
    print("Offset", i, "observed", count, "decision", action, flush=True)
    g.reconcile(fl, q.addr[leader], rows[:end], count)
    after = q.snapshot(f"majority-{end}", rows[:end])
    check(after[:2] == elected[:2] and after[2] == index+end-count, "write count")
    q.start(missing, f"return-{end}")
    full = q.snapshot(f"rejoined-{end}", rows[:end])
    check(full[1] >= term and full[2] >= after[2], "rejoin regression")
    case = dict(offset=i, isolated=state[0], prior_term=state[1], prior_index=state[2],
                restored_leader=leader, restored_term=term, observed=count,
                decision=action, last_returned=missing,
                error_sha256=g.sha(out/f"client-{i}.txt"))
    return full, case


def run():
    root = out.parent
    prior = json.loads((root/"report.json").read_bytes())
    rev = (root/"source.txt").read_text().splitlines()[0]
    raw = (root/"committed.tsv").read_bytes()
    rows = [s.split("\t", 2)[1:] for s in raw.decode().splitlines()]
    check(prior["faraday"] == rev and prior["ferrumlog"] == g.PIN and
          prior["reports"] == 10 and prior["replay_appends"] == 0 and
          prior["committed_sha256"] == g.sha(root/"committed.tsv") and
          len(rows) == 10 and raw == g.stream(rows) == (root/"single/expected.tsv").read_bytes(),
          "baseline mismatch")
    sockets = {n: socket.socket() for n in q.nodes}
    try:
        for n, s in sockets.items():
            s.bind(("127.0.0.1", 0))
            q.addr[n] = f"127.0.0.1:{s.getsockname()[1]}"
        for n in q.nodes:
            sockets[n].close()
            q.start(n, "initial")
    finally:
        for s in sockets.values():
            s.close()
    leader, _, _ = q.snapshot("ready")
    check(g.cli(fl, q.addr[leader], "create-topic", g.TOPIC).startswith(b"created topic "), "topic")
    g.reconcile(fl, q.addr[leader], rows[:3], 0)
    state = q.snapshot("prefix", rows[:3])
    state, first = recover(rows, 3, 8, state)
    state, second = recover(rows, 8, 10, state)
    g.reconcile(fl, q.addr[state[0]], rows, 10)
    check(q.snapshot("replay", rows) == state, "replay changed Raft state")
    final = (out/f"replay-{state[0]}.tsv").read_bytes()
    check(final == raw, "replay mismatch")
    for p in q.live.values():
        check(p.poll() is None, "early exit")
        p.terminate()
    for p in q.live.values():
        check(p.wait(15) == 0, "shutdown")
    (out/"committed.tsv").write_bytes(final)
    report = dict(schema="faraday-paper-quorum-v1", faraday=rev, ferrumlog=g.PIN,
                  runner_sha256=g.sha(Path(__file__)), baseline_sha256=g.sha(root/"report.json"),
                  cases=[first, second], stages=q.stages, endpoints=q.addr, reports=len(rows),
                  committed_sha256=g.sha(out/"committed.tsv"),
                  replay_appends=len(final.splitlines())-len(rows),
                  live_trading=False, aws_verified=False, gate4_closed=False)
    (out/"report.json").write_text(json.dumps(report, indent=2, sort_keys=True)+"\n")


if __name__ == "__main__":
    try:
        run()
    finally:
        for p in q.live.values():
            if p.poll() is None:
                p.kill()
        for p in q.live.values():
            p.wait(10)
