"""Ownership handoff on v4 with one command in flight. Both orderings."""
import hashlib, re, secrets, shutil, signal, socket, struct, subprocess as sp
from contextlib import ExitStack, contextmanager

from gate4_fork import IOC, accepted
from gate4_owner import ARGS, ENV, check, login, paused, receive, sha, wait
from gate4_settle import admit, grant, refused

JOURNAL = "venue/shard-00.journal"
IDENTITY = r"^identity history=([0-9a-f]{32}) generation=(\d+) epoch=(\d+)$"
PORT = r"^order entry on 127\.0\.0\.1:(\d+)$"


@contextmanager
def venue(root, tools, key, mode="resume"):
    """Start one copy. Yield the process, its address and its identity."""
    keys = tools / root.name
    keys.write_text(f"7 {key}\n")
    log = root / "startup"
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sink:
        sink.bind(("127.0.0.1", 0))
        feed = f"127.0.0.1:{sink.getsockname()[1]}"
        cmd = [tools / "planckd", *ARGS, "--durable", "--listen", "127.0.0.1:0",
               "--retransmit", "127.0.0.1:0", "--feed", feed, "--huge", "off",
               "--idle", "sleep", "--heartbeat", "0", "--idle-timeout", "0",
               "--clients", keys, "--identity", mode]
        with log.open("xb") as f:
            p = sp.Popen(cmd, cwd=root, env=ENV, stdin=sp.DEVNULL, stdout=f,
                         stderr=sp.STDOUT)
        try:
            wait(p, lambda: "\nready\n" in log.read_text())
            body = log.read_text()
            (history, generation, epoch), = re.findall(IDENTITY, body, re.M)
            port, = re.findall(PORT, body, re.M)
            yield p, ("127.0.0.1", int(port)), history, int(generation), int(epoch)
        finally:
            if p.poll() is None:
                p.kill()
            p.wait()


def stop(p, sig=signal.SIGTERM):
    p.send_signal(sig)
    check(p.wait(10) == (-9 if sig == signal.SIGKILL else 0), "shutdown")


def session(stack, addr, key, epoch, expect, root):
    """Log in as client 7, resuming from the epoch of its last session."""
    sock = stack.enter_context(socket.create_connection(addr, 5))
    login(sock, key, epoch)
    ack = receive(sock, 40)
    check(struct.unpack("<HHHHQQQQ", ack) == (40, 2, 7, 0, *expect), "login")
    (root / "login.bin").write_bytes(ack)
    return sock, ack


def grown(p, root, size):
    """Wait for the startup close to reach the journal."""
    wait(p, lambda: (root / JOURNAL).stat().st_size > size)


def successor(base, journal):
    check(len(journal) > len(base) and journal.startswith(base),
          "journal does not extend the handoff")


def stopped(root, tools, history, generation, closes, orders):
    audit = sp.check_output([tools / "planck-state-audit", *ARGS], cwd=root,
                            env=ENV, text=True, timeout=15)
    (root / "audit").write_text(audit)
    dump = sp.check_output([tools / "planck-replay", "--file", JOURNAL, "--dump"],
                           cwd=root, env=ENV, text=True, timeout=15)
    (root / "replay").write_text(dump)
    total = closes + orders
    counts = f"commands={total} reports={2 * orders} events=0 trades=0 resting=0\n"
    start = f"audit_version=1 history={history} generation={generation}\n"
    check(audit.startswith(start) and counts in audit
          and audit.endswith("state audit verified\n"), "audit")
    check(f"commands={total} new_orders={orders} cancels=0 closes={closes} " in dump
          and dump.endswith("intact\n"), "replay")
    return dict(generation=generation, commands=total, new_orders=orders,
                reports=2 * orders, journal=sha(root / JOURNAL))


def demonstrate(out, tools, ordering):
    """Move ownership to a successor while client order 1 is in flight."""
    first = ordering == "commit_first"
    seed, old, new = (out / name for name in ("seed", "original", "successor"))
    record = out / "owner"
    for path in (seed / "venue", record):
        path.mkdir(parents=True)
    k, ka, ks = [secrets.randbits(62) + 1 for _ in range(3)]
    check(len({k, ka, ks}) == 3, "key collision")
    with venue(seed, tools, k, "create") as (p, _, history, g, e0):
        check(int(history, 16) and g == 1, "seed identity")
        stop(p)
    origin = (seed / JOURNAL).read_bytes()
    grant(record, 1, history, 1, e0, "seed", sha(seed / JOURNAL))
    shutil.copytree(seed / "venue", old / "venue")
    with ExitStack() as stack:
        a, addr, ha, ga, ea = stack.enter_context(venue(old, tools, ka))
        check((ha, ga) == (history, 2) and ea != e0, "old owner identity")
        grown(a, old, len(origin))
        grant(record, 2, history, 2, ea, "original", sha(seed / JOURNAL))
        sa, ack_a = session(stack, addr, ka, 0, (ea, 1, 1, 0), old)
        check(admit(record, history, 2, ack_a) == 2, "old owner refused")
        if first:
            sa.sendall(IOC)
            order = accepted(sa, old)
            stop(a, signal.SIGKILL)
        else:
            a.send_signal(signal.SIGSTOP)
            wait(a, lambda: paused(a))
            sa.sendall(IOC)
        base = (old / JOURNAL).read_bytes()
        shutil.copytree(old / "venue", new / "venue")
        s, to, hs, gs, es = stack.enter_context(venue(new, tools, ks))
        check((hs, gs) == (history, 3) and es not in (e0, ea), "successor identity")
        grown(s, new, len(base))
        successor(base, (new / JOURNAL).read_bytes())
        no = dict(seed_copy=refused(successor, base, origin))
        grant(record, 3, history, 3, es, "successor", hashlib.sha256(base).hexdigest())
        no["old_owner"] = refused(admit, record, history, 2, ack_a)
        seen = (es, 1, 3, 1) if first else (es, 1, 1, 0)
        ss, ack_s = session(stack, to, ks, ea, seen, new)
        check(admit(record, history, 3, ack_s) == 3, "successor refused")
        if first:
            check(accepted(ss, new) == order and (new / "reports.bin").read_bytes()
                  == (old / "reports.bin").read_bytes(), "changed recovery")
            claim = "terminal on the owner, recovered once"
        else:
            a.send_signal(signal.SIGCONT)
            order = accepted(sa, old)
            no["late_reports"] = refused(admit, record, history, 2, ack_a)
            check(s.poll() is None, "successor exited early")
            stop(a)
            claim = "void on the stale writer, absent on the owner"
        stop(s)
    was = stopped(old, tools, history, 2, 2, 1)
    now = stopped(new, tools, history, 3, 3, int(first))
    print(ordering, "|", claim, "| not resent")
    return dict(ordering=ordering, history=history, seed_epoch=e0, original_epoch=ea,
                successor_epoch=es, order=order, refusals=no, original=was,
                successor=now, handoff=hashlib.sha256(base).hexdigest(),
                claim=claim, resent=False, void_orders=0 if first else 1, trades=0)
