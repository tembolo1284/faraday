"""Negative control for v4. Only fork an empty, stopped, synthetic history."""
import re, secrets, shutil, signal, socket, struct, subprocess as sp
from contextlib import contextmanager
from time import monotonic_ns

from gate4_owner import ARGS, ENV, check, login, paused, receive, sha, wait

IOC = struct.pack("<HHHBBQiIB7x", 32, 16, 1, 0, 0, 1, 9000000, 1, 1)


@contextmanager
def venue(root, tools, key, seed=False):
    keys = tools / root.name
    keys.write_text(f"7 {key}\n")
    log = root / "startup"
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sink:
        sink.bind(("127.0.0.1", 0))
        cmd = [tools/"planckd", *ARGS, "--durable", "--listen", "127.0.0.1:0",
               "--retransmit", "127.0.0.1:0", "--feed", f"127.0.0.1:{sink.getsockname()[1]}",
               "--huge", "off", "--idle", "sleep", "--heartbeat", "0", "--idle-timeout", "0",
               "--clients", keys, "--identity", "create" if seed else "resume"]
        with log.open("xb") as f:
            p = sp.Popen(cmd, cwd=root, env=ENV, stdin=sp.DEVNULL, stdout=f, stderr=sp.STDOUT)
        sock = None
        try:
            wait(p, lambda: "\nready\n" in log.read_text())
            body = log.read_text()
            (h, g, e), = re.findall(r"^identity history=([0-9a-f]{32}) generation=(\d+) epoch=(\d+)$", body, re.M)
            epoch = int(e)
            check(int(h, 16) and int(g) == (1 if seed else 2) and 0 < epoch < 2**64, "identity")
            if not seed:
                port, = re.findall(r"^order entry on 127\.0\.0\.1:(\d+)$", body, re.M)
                sock = socket.create_connection(("127.0.0.1", int(port)), 5)
                login(sock, key, 0)
                ack = receive(sock, 40)
                check(ack == struct.pack("<HHHHQQQQ", 40, 2, 7, 0, epoch, 1, 1, 0), "login")
                (root/"login.bin").write_bytes(ack)
            yield p, sock, h, epoch
            p.terminate()
            check(p.wait(10) == 0, "shutdown")
        finally:
            if p.poll() is None:
                p.kill()
            p.wait()
            if sock is not None:
                sock.close()


def accepted(sock, root):
    pair = receive(sock, 64)
    (root/"reports.bin").write_bytes(pair)
    a, b = struct.iter_unpack("<HHIQQQ", pair)
    check(a[:4] == (32, 32, 0, 1) and a[4] > 0 and
          b == (32, 35, 1, a[4], 1, a[5]), "expected accepted then IOC canceled")
    return a[4]


def demonstrate(out, tools):
    seed, old, new = (out/name for name in ("seed", "original", "replacement"))
    (seed/"venue").mkdir(parents=True)
    k, ka, kb = [secrets.randbits(62)+1 for _ in range(3)]
    check(len({k, ka, kb}) == 3, "key collision")
    with venue(seed, tools, k, True) as (_, _, history, e):
        pass
    for branch in (old, new):
        shutil.copytree(seed/"venue", branch/"venue")
        for name in ("venue.identity", "shard-00.journal"):
            check(sha(seed/"venue"/name) == sha(branch/"venue"/name), "bad copy")
    (out/"ioc.bin").write_bytes(IOC)
    with venue(old, tools, ka) as (a, sa, ha, ea):
        a.send_signal(signal.SIGSTOP)
        wait(a, lambda: paused(a))
        times = {"paused": monotonic_ns()}
        sa.sendall(IOC)
        times["queued"] = monotonic_ns()
        with venue(new, tools, kb) as (b, sb, hb, eb):
            check(history == ha == hb and len({e, ea, eb}) == 3, "lineage")
            sb.sendall(IOC)
            id_b = accepted(sb, new)
            times["replacement_reports"] = monotonic_ns()
            a.send_signal(signal.SIGCONT)
            id_a = accepted(sa, old)
            times["original_reports"] = monotonic_ns()
            check(b.poll() is None and id_a == id_b, "expected identical IDs on two live copies")
    for branch in (old, new):
        audit = sp.check_output([tools/"planck-state-audit", *ARGS], cwd=branch,
                                env=ENV, text=True, timeout=15)
        (branch/"audit").write_text(audit)
        check(audit.startswith(f"audit_version=1 history={history} generation=2\n")
              and "commands=3 reports=2 events=0 trades=0 resting=0\n" in audit
              and audit.endswith("state audit verified\n"), "audit")
        dump = sp.check_output([tools/"planck-replay", "--file", "venue/shard-00.journal",
                                "--dump"], cwd=branch, env=ENV, text=True, timeout=15)
        (branch/"replay").write_text(dump)
        check([x.split(" ", 2)[2] for x in dump.splitlines()[1:4]] ==
              ["all sessions closed", "all sessions closed",
               "session=7 buy symbol=1 qty=1 price=9000000 ioc client_order_id=1"]
              and "commands=3 new_orders=1 " in dump and dump.endswith("intact\n"), "replay")
    print("V4 COUNTEREXAMPLE - both copies accepted client order 1. Gate 4 OPEN.")
    return dict(history=history, generation=2, seed_epoch=e, replacement_epoch=eb,
                original_epoch=ea, replacement_order=id_b, original_order=id_a,
                result="double-admission", fenced=False, trades=0, observed_ns=times)
